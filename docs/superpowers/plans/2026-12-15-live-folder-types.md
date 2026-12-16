# Live Folder Types (Issues + Feeds) Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Live Folders gain two new types. GitHub Issues reuses the GitHub sign-in and
filters. Feed folders take an RSS/Atom feed or a page that links to one.

**Architecture:** `LiveSource` gains `.issues(GitHubQuery)` and `.feed(FeedSource)`.
`Folder` stores PR sources under the old `live` key and new kinds under a new
`liveSource` key that older builds ignore. The GitHub refresh path takes an `issues`
flag. Feeds get a token-free fetch and parse path in `VaneLiveFolders`. Both reuse the
existing reconcile (`plan`/`mine`/`dismissed`/`applyLive`) with a pluggable row matcher.

**Tech Stack:** Swift, SwiftUI, Foundation `XMLParser`/`URLSession`. No new dependencies.

**Spec:** `docs/superpowers/specs/2026-12-15-live-folder-types-design.md`

## Global Constraints

- Old builds: a new-kind folder must decode through the *old* `Folder` shape as a plain folder (`live == nil`), and `Pins` must still decode.
- A future unknown kind under `liveSource` must decode as nil on this build. It must not throw.
- Feed rows are http(s) only. Feed fetches use an ephemeral session: no cookies, no credentials, no shared cache.
- Feed refresh floor: 15 min (`LiveFolders.feedMinimum = 900`). The GitHub floor stays 60 s.
- Feed cap: 25 newest entries. Response cap: 5 MB. Request timeout: 20 s.
- Feed rows match by exact URL. GitHub rows keep the prefix match.
- "Review Requested" is not offered for issues. An issues query holding it searches as `involves:@me`.
- No GUI launches or real-mouse tests by agents. Validate with `swift build` and `./.build/debug/vane selfcheck --pure`.
- Per-frame code stays in `vane`. Feed parsing and fetching go in `VaneLiveFolders`.

## Review Focus

1. A feed whose entries all share one `<link>` (podcasts) must produce distinct rows from their `enclosure` URLs, not one row. Test in Task 3.
2. Atom feeds with several `<link>` elements (`rel="self"`, `rel="replies"`) must take `rel="alternate"` or the rel-less one. Test in Task 3.
3. Feed HTML with entities or CDATA in titles (`&amp;`, `<![CDATA[…]]>`) must come out as plain text. Test in Task 3.
4. Switching an existing PR folder to Issues in Edit must write the `liveSource` key and clear `live`, so it never stays as a PR folder on disk. Test in Task 1.
5. A page link that resolves to a relative feed `href` (`/feed.xml`) must resolve against the page URL. Test in Task 3.

---

### Task 1: Storage. `LiveSource` kinds and the `Folder` key split

**Files:**
- Modify: `Sources/Vane/LiveFolders.swift:14-23` (LiveSource)
- Modify: `Sources/Vane/Folders.swift:10-60` (Folder storage + CodingKeys)
- Test: `Sources/VaneLiveFolders/LiveFoldersChecks.swift` (in `GitHub.check()`)

**Interfaces:**
- Produces: `LiveSource.issues(GitHubQuery)` and `LiveSource.feed(FeedSource)`.
- Produces: `package struct FeedSource: Codable, Equatable, Sendable { var url: String; var site: String }`.
- Produces: `LiveSource.title: String`. For `.issues`, the filter title (with "Issues" as the default folder name in `LiveFoldersState.issues`). For `.feed`, `site`.
- Produces: `LiveSource.noun: String`. "pull request", "issue" or "post".
- Produces: `LiveSource.github: GitHubQuery?` and `LiveSource.isIssues: Bool` helpers.
- Produces: `Folder.live` stays the read/write API, but it becomes computed over two stored fields: `legacyLive` (coding key `"live"`, only ever `.github`) and `newLive: LenientLiveSource?` (coding key `"liveSource"`, where decoding an unknown kind yields nil).

- [ ] **Step 1: Write failing checks.**
  - "issues folder reads as a plain folder on an older build": encode a `Folder` with `.issues(GitHubQuery())`. Decode it with a private copy of the old shape (`struct OldFolder: Codable { var id: UUID; var name: String; var live: OldSource? }` where `enum OldSource: Codable { case github(GitHubQuery) }`). Assert it decodes and `live == nil`.
  - "feed folder reads as a plain folder on an older build": the same, for `.feed`.
  - "PR folder keeps the old key": the old-shape decode gives `.github`.
  - "new kinds round-trip": encode then decode a `Folder` for each kind and get it back equal.
  - "unknown future kind decodes as nil, not a throw": JSON `"liveSource":{"linear":{}}` decodes to a folder with `live == nil`.
  - "switching PR→issues moves keys": set `.github`, then `.issues`, encode, and assert there's no `"live"` key.
- [ ] **Step 2:** Run `swift build && ./.build/debug/vane selfcheck --pure`. Expected: the build fails (no `.issues`).
- [ ] **Step 3: Implement.** Give `Folder` an explicit `CodingKeys` that lists every stored property, mapping `legacyLive = "live"` and `newLive = "liveSource"`. Keep the synthesized init/encode/decode. The `live` setter routes `.github` to `legacyLive` and everything else to `newLive`, clearing the other. `LenientLiveSource` is a one-field wrapper whose `init(from:)` does `try? LiveSource(from:)`. A nil result means the field decodes as a wrapper holding nil, and `live` reads it as nil. Fix the memberwise-init call sites the compiler flags.
- [ ] **Step 4:** Run `swift build && ./.build/debug/vane selfcheck --pure`. Expected: all checks pass, including the new ones.
- [ ] **Step 5:** Commit: "Live Folders: storage for new folder kinds that older builds read as plain folders".

### Task 2: GitHub Issues

**Files:**
- Modify: `Sources/Vane/LiveFolders.swift` (`GitHub.detailURL`, `menuPR`, `State.says`, archive wording, `newIssuesFolder`)
- Modify: `Sources/VaneLiveFolders/LiveFolders.swift` (`terms`, `search`, `decode`, `live()`, `refresh`, `fetchAuthorized`, `ask`, `pending.thenCreate`)
- Modify: `Sources/VaneLiveFolders/LiveFoldersSignIn.swift:149` (`fetch`)
- Modify: `Sources/VaneLiveFolders/LiveFolderSheet.swift` (Pull Requests/Issues picker; hide `reviewRequested` for issues)
- Modify: `Sources/Vane/LiveFoldersHooks.swift` (`askForLiveFolder` gains `kind`)
- Test: `Sources/VaneLiveFolders/LiveFoldersChecks.swift`

**Interfaces:**
- Consumes: Task 1's `LiveSource.issues` and `.github`.
- Produces: `GitHub.terms(_ q: GitHubQuery, issues: Bool = false, now: Date = .now) -> String` and `GitHub.search(_ q: GitHubQuery, issues: Bool = false) -> URL?`.
- Produces: `GitHub.decode(_ data: Data, issues: Bool = false) -> [PR]?`, which keeps only `/issues/<n>` URLs when `issues`, and only `/pull/<n>` otherwise.
- Produces: `GitHub.detailURL(_:)`, which accepts both `pull` (→ `/pulls/n`) and `issues` (→ `/issues/n`).
- Produces: `TabStore.newIssuesFolder() -> Folder?` (named `LiveFoldersState.issues = "Issues"`).
- Produces: `LiveFoldersHooks.askForLiveFolder(store, kind: LiveKind, sheet:)` with `package enum LiveKind { case pullRequests, issues }`. `pending.thenCreate` becomes `LiveKind?`.

- [ ] **Step 1: Write failing checks.**
  - `terms(GitHubQuery(), issues: true) == "is:issue is:open involves:@me"`
  - `terms(GitHubQuery(filter: .reviewRequested), issues: true) == "is:issue is:open involves:@me"`
  - `terms(GitHubQuery(repo: "apple/swift"), issues: true) == "is:issue is:open involves:@me repo:apple/swift"`
  - `detailURL("https://github.com/a/b/issues/7")?.absoluteString == "https://api.github.com/repos/a/b/issues/7"`
  - `decode(sample with one /issues/ and one /pull/ item, issues: true)?.map(\.url) == [issue url]`
  - The detail decoding of `{"state":"closed","user":{"login":"x"}}` gives state `.closed`.
- [ ] **Step 2:** Build and selfcheck. Expected: compile failure on the new signatures.
- [ ] **Step 3: Implement.**
  - `live()` returns `[UUID: LiveSource]`, and `refresh` switches on the kind. GitHub kinds go through the existing token path, with `issues` threaded to `fetch`/`terms`/`decode`.
  - `menuPR`/`livePullRequest`/`archivePullRequest` accept issue rows.
  - Announcements and `says` use `noun`.
  - The sheet's "What" picker (Pull Requests / Issues) sits above Filter, and the filter list drops `.reviewRequested` when Issues is picked.
  - Commit builds `.issues` or `.github`.
- [ ] **Step 4:** Build and selfcheck. Expected: all pass.
- [ ] **Step 5:** Commit: "Live Folders: GitHub Issues folders".

### Task 3: Feed parsing and discovery (pure)

**Files:**
- Create: `Sources/VaneLiveFolders/Feeds.swift`
- Create: `Sources/VaneLiveFolders/FeedsChecks.swift`
- Modify: wherever `GitHub.check()` is collected (`Sources/VaneChecks/SelfCheck.swift`) to add `Feeds.check()`

**Interfaces:**
- Produces: `package enum Feeds`:
  - `struct Entry: Equatable, Sendable { let url: String; let title: String; let date: Date? }`
  - `struct Parsed: Equatable, Sendable { let title: String; let site: String?; let entries: [Entry] }`
  - `static func parse(_ data: Data) -> Parsed?`. Returns nil when the body is not RSS 2.0, Atom or RDF.
  - `static func discover(_ html: Data, base: URL) -> URL?`. Returns the first alternate rss/atom link, resolved against `base`, http(s) only.
  - `static func newest(_ p: Parsed, cap: Int = 25) -> [Entry]`. Sorted by date descending when every entry has a date, feed order otherwise, then capped.
  - `static func web(_ raw: String) -> String?`. Returns a URL string only if it is http(s) with a host.
  - `static let maxBytes = 5_000_000`.

- [ ] **Step 1: Write failing checks in `Feeds.check() -> [(String, Bool)]`, with inline XML fixtures.**
  - RSS 2.0, two items: urls and titles match, and `Parsed.title` is the channel title.
  - Atom with `<link rel="self">`, `<link rel="alternate">` and `<link rel="replies">`: the url is the alternate one.
  - RDF/RSS 1.0, one item: parsed.
  - A podcast where both items' `<link>` is the show page and their enclosures differ: the urls are the enclosures.
  - A `javascript:alert(1)` link is dropped. So is `file:///etc/passwd`.
  - A title of `<![CDATA[A & B]]>` and a title of `A &amp; B` both give `"A & B"`.
  - An HTML page with `<link rel="alternate" type="application/atom+xml" href="/feed.xml">` and base `https://ex.com/blog/` gives `https://ex.com/feed.xml`.
  - An HTML page with no feed link gives nil. Non-XML bytes give nil from `parse`.
  - `newest` with 30 dated entries gives 25, newest first.
- [ ] **Step 2:** Build and selfcheck. Expected: compile failure.
- [ ] **Step 3: Implement.**
  - Use an `XMLParser` delegate with `shouldResolveExternalEntities = false`. Pick the link per Atom `rel`, falling back to `guid isPermaLink`.
  - Pick the enclosure for an entry whose link duplicates another entry's or the channel link.
  - Do discovery with a tolerant regex over `<link …>` tags. Ponytail: regex, not an HTML parser, because only `<link rel=alternate>` matters.
- [ ] **Step 4:** Build and selfcheck. Expected: all pass.
- [ ] **Step 5:** Commit: "Live Folders: feed parsing and discovery".

### Task 4: Feed refresh and the reconcile matcher

**Files:**
- Modify: `Sources/Vane/LiveFolders.swift` (`GitHub.mine`/`plan`/`dismissed`/`row(of:)` take `exact: Bool = false`; `Row` gains `date: Date?`; feed subtitle)
- Modify: `Sources/VaneLiveFolders/LiveFolders.swift` (feed branch of `refresh`, `apply` for feeds, `feedMinimum`)
- Modify: `Sources/VaneLiveFolders/Feeds.swift` (`fetch`)
- Test: `Sources/VaneLiveFolders/FeedsChecks.swift`

**Interfaces:**
- Consumes: Task 3's `Feeds.parse`/`newest`. Task 1's `.feed(FeedSource)`.
- Produces: `Feeds.fetch(_ url: URL) async -> Result<Parsed, GitHub.Trouble>`, which uses an ephemeral session, a 20 s timeout and `maxBytes`. A non-http(s) redirect means `.refused(0)`. Offline means `.offline`. An unparseable body means `.badQuery`.
- Produces: `Feeds.resolve(_ raw: String) async -> Result<(FeedSource, Parsed), GitHub.Trouble>`. It fetches the URL; if the body is HTML it runs `discover` and then fetches the result.
- Produces: `LiveFolders.feedMinimum: TimeInterval = 900`.
- `Trouble` messages for feed folders say "the feed", not "GitHub". Add `func message(feed: Bool)`, or pick the wording at the call site.

- [ ] **Step 1: Write failing checks.**
  - `GitHub.plan(have: ["https://ex.com/a/b"], want: ["https://ex.com/a"], closing: [], exact: true).add == ["https://ex.com/a"]`. With exact matching, a prefix doesn't count.
  - `GitHub.mine(["https://ex.com/"+"x"], owned: ["https://ex.com/"], exact: true) == []`.
  - `GitHub.dismissed(previous: [], owned: ["u1"], have: [], want: ["u1"], exact: true) == ["u1"]`.
  - `Row(author: "The Verge", state: .open, date: <2 h ago>).subtitle` starts with `"The Verge · "`.
- [ ] **Step 2:** Build and selfcheck. Expected: compile failure on `exact:`.
- [ ] **Step 3: Implement.**
  - Thread `exact` into `row(_:isFor:)` use sites.
  - The feed branch of `refresh` skips the token, honours `feedMinimum`, and calls `Feeds.fetch`. Success maps to `PR`-like rows with url, title and `author = site`, then goes through the existing `apply` path with `exact: true`.
  - Failure inserts into `failing` and keeps the rows.
  - Feed goodbyes use `.unavailable` (no badge).
- [ ] **Step 4:** Build and selfcheck. Expected: all pass.
- [ ] **Step 5:** Commit: "Live Folders: feed folders refresh".

### Task 5: Making and editing folders (UI) and docs

**Files:**
- Modify: `Sources/Vane/UI.swift:4042` and `:4572` (`New Live Folder` becomes a `Menu` with "GitHub Pull Requests", "GitHub Issues" and "Feed…")
- Create: `Sources/VaneLiveFolders/FeedFolderSheet.swift` (URL field, name field, Create/Save, an inline problem line, a spinner while resolving)
- Modify: `Sources/VaneLiveFolders/InstallLiveFolders.swift` (route the sheet hook by the editing folder's kind; a new `feedSheet` hook)
- Modify: `Sources/Vane/LiveFoldersHooks.swift`
- Modify: `docs/INTEGRATIONS.md` (rename the section to "Live Folders"; add Issues and Feeds; describe the old-build limit), `docs/DATA-AND-PRIVACY.md:300`, `README.md:71`

**Interfaces:**
- Consumes: `LiveFoldersHooks.askForLiveFolder(store, kind:, sheet:)` (Task 2), `Feeds.resolve` (Task 4), and `TabStore.newLiveFolder(named:source:)`/`editLiveFolder` (existing).
- Produces: `LiveFoldersHooks.feedSheet: (TabStore, Folder?) -> AnyView`.

- [ ] **Step 1:** Implement the menu and the feed sheet. "Feed…" opens the feed sheet. Create runs `Feeds.resolve`; on failure it shows "No feed found at that address." inline; on success it calls `newLiveFolder(named: name.isEmpty ? parsed.title : name, source: .feed(source))`. Edit on a feed folder opens the feed sheet prefilled.
- [ ] **Step 2:** Run `swift build && ./.build/debug/vane selfcheck --pure`. Expected: all pass.
- [ ] **Step 3:** Update the docs, then run `git diff --check`.
- [ ] **Step 4:** Commit: "Live Folders: menu and feed sheet; docs".
- [ ] **Step 5:** Visual sign-off. Render SwiftUI previews or offscreen snapshots of the menu, the feed sheet and the edit sheet with Issues picked, without taking over the screen. Show them to the user before merging.
