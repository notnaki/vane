import Foundation
import Security
import vane
import VaneCore

// Moved out of Sources/Vane/LiveFolders.swift: `vane selfcheck`'s live folder checks.

extension LiveCredentialCache {
    package static func check() -> [(String, Bool)] {
        var cache = LiveCredentialCache()
        let denied = cache.read { .unavailable(-25308) }
        let recorded = cache.unavailableStatus == -25308
        let recovered = cache.read { .found(account: "fixture", password: "nonsecret-fixture") }
        var reread = false
        let cached = cache.read { reread = true; return .missing }
        var fresh = LiveCredentialCache()
        _ = fresh.read { .missing }
        let appeared = fresh.read { .found(account: "fixture", password: "nonsecret-fixture") }
        var old = LiveCredentialCache(login: "fixture", token: "old-fixture")
        let replaced = old.replacement(after: "old-fixture") { .found(account: "fixture", password: "new-fixture") }
        let unchanged = old.replacement(after: "new-fixture") { .found(account: "fixture", password: "new-fixture") }
        var pending = LiveCredentialCache(login: "fixture", token: "new-fixture")
        var touched = false
        let newer = pending.replacement(after: "old-fixture") { touched = true; return .missing }
        let unavailable = old.replacement(after: "new-fixture") { .unavailable(-25308) }
        return [
            ("401 retries once with a changed persisted token", replaced?.token == "new-fixture"),
            ("401 never retries the same rejected token", unchanged == nil),
            ("late 401 preserves a newer sign-in", newer?.token == "new-fixture" && !touched),
            ("401 with inaccessible keychain does not retry", unavailable == nil),
            ("inaccessible keychain remains distinct from signed out", denied == nil && recorded),
            ("GitHub sign-in recovers after transient startup keychain failure", recovered?.login == "fixture" && cache.unavailableStatus == nil),
            ("successful token avoids repeated plaintext keychain reads", !reread && cached?.token == "nonsecret-fixture"),
            ("missing startup credential is retried when it becomes available", appeared?.login == "fixture"),
        ]
    }
}

// MARK: - check

/// `Folder(name:live:owned:dismissed:)`: the memberwise initializer is not visible outside `vane`.
private func makeFolder(_ name: String, live: LiveSource? = nil, owned: [String]? = nil,
                        dismissed: [String]? = nil) -> Folder {
    var folder = Folder(id: UUID(), name: name)
    folder.live = live
    folder.owned = owned
    folder.dismissed = dismissed
    return folder
}

extension GitHub {
    /// The whole of the live folder that does not need a network: the query, the decode,
    /// the reconcile, the prefix match and the refresh floor.
    package nonisolated static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        // The query.
        assert("the default folder asks for every open pull request you are part of",
               terms(GitHubQuery()) == "is:pr is:open (involves:@me OR review-requested:@me)")
        assert("each filter is one qualifier",
               GitHubQuery.Filter.allCases.map { terms(GitHubQuery(filter: $0), issues: $0 == .involved).split(separator: " ").last! }
                   == ["involves:@me", "review-requested:@me", "assignee:@me", "author:@me", "mentions:@me", "user:@me"])
        assert("a repository narrows it",
               terms(GitHubQuery(repo: "apple/swift")) == "is:pr is:open (involves:@me OR review-requested:@me) repo:apple/swift")
        assert("a repository stands for your own ones: an organisation's is none of them",
               terms(GitHubQuery(filter: .onMyRepos, repo: "acme/app")) == "is:pr is:open repo:acme/app")
        // Issues: the same search, `is:issue`, and no "Review Requested" (issues have no reviews).
        assert("an issues folder asks for open issues",
               terms(GitHubQuery(), issues: true) == "is:issue is:open involves:@me")
        assert("…and reads Review Requested as Involving Me",
               terms(GitHubQuery(filter: .reviewRequested), issues: true) == "is:issue is:open involves:@me")
        assert("…and narrows to a repository the same way",
               terms(GitHubQuery(repo: "apple/swift"), issues: true)
                   == "is:issue is:open involves:@me repo:apple/swift")
        assert("an issue page has a detail endpoint",
               detailURL("https://github.com/a/b/issues/7")?.absoluteString
                   == "https://api.github.com/repos/a/b/issues/7")
        let mixed = Data(#"{"items":[{"html_url":"https://github.com/a/b/issues/1","title":"I","number":1},{"html_url":"https://github.com/a/b/pull/2","title":"P","number":2}]}"#.utf8)
        assert("an issues folder keeps only issue pages",
               decode(mixed, issues: true)?.map(\.url) == ["https://github.com/a/b/issues/1"])
        assert("…and a pull-request folder only pull-request pages",
               decode(mixed)?.map(\.url) == ["https://github.com/a/b/pull/2"])
        assert("a closed issue says Closed",
               detail(Data(#"{"state":"closed","user":{"login":"x"}}"#.utf8))?.state == .closed)
        assert("the search url escapes the spaces rather than sending them",
               search(GitHubQuery())?.absoluteString
                   == "https://api.github.com/search/issues?q=is:pr%20is:open%20(involves:@me%20OR%20review-requested:@me)&advanced_search=true&per_page=100")
        assert("…and per_page is the page size, not a guess",
               search(GitHubQuery())?.absoluteString.hasSuffix("per_page=\(perPage)") == true)
        assert("a folder holds up to two hundred pull requests", perPage * maximumPages == 200)

        // Paging.
        let pageTwo = "https://api.github.com/search/issues?q=is%3Apr&per_page=100&page=2"
        assert("the next page comes from the Link header",
               nextPage("<\(pageTwo)>; rel=\"next\", <https://api.github.com/search/issues?q=is%3Apr&per_page=100&page=5>; rel=\"last\"")?.absoluteString == pageTwo)
        assert("…in any position",
               nextPage("<https://api.github.com/search/issues?page=1>; rel=\"prev\", <\(pageTwo)>; rel=\"next\"")?.absoluteString == pageTwo)
        assert("the last page links to no next one",
               nextPage("<https://api.github.com/search/issues?page=1>; rel=\"first\"") == nil && nextPage(nil) == nil)
        assert("a next page off the search endpoint is not followed with the token",
               nextPage("<https://evil.example/search/issues?page=2>; rel=\"next\"") == nil
                   && nextPage("<http://api.github.com/search/issues?page=2>; rel=\"next\"") == nil
                   && nextPage("<https://api.github.com/user?page=2>; rel=\"next\"") == nil)

        // A repo name goes into that query, so it is checked before it does.
        assert("owner/name is a repository", repository("apple/swift") == "apple/swift")
        assert("…with the spaces around it trimmed", repository("  apple/swift ") == "apple/swift")
        assert("dots, dashes and underscores are all real repository names",
               repository("some-owner/my_repo.js") == "some-owner/my_repo.js")
        assert("one name is not a repository", repository("swift") == nil)
        assert("three are not either", repository("a/b/c") == nil)
        assert("an empty half is not", repository("apple/") == nil && repository("/swift") == nil)
        assert("a smuggled qualifier is refused, not escaped",
               repository("apple/swift is:merged") == nil)
        assert("…and so is one hidden behind a space", repository("a b/c") == nil)
        assert("a folder with a bad repo asks for every repository instead",
               terms(GitHubQuery(repo: "not a repo")) == "is:pr is:open (involves:@me OR review-requested:@me)")

        // "Active in". A fixed date, because the qualifier is a date and a check against
        // "whenever this ran" would pass however the arithmetic went.
        let noon = Date(timeIntervalSince1970: 1_757_246_400)     // 2025-09-07 12:00 UTC
        assert("any time asks for no date at all",
               terms(GitHubQuery(), now: noon) == "is:pr is:open (involves:@me OR review-requested:@me)")
        assert("last 7 days is a date a week back",
               terms(GitHubQuery(age: .week), now: noon)
                   == "is:pr is:open (involves:@me OR review-requested:@me) updated:>=2025-08-31")
        assert("last 30 days is a month back",
               terms(GitHubQuery(age: .month), now: noon)
                   == "is:pr is:open (involves:@me OR review-requested:@me) updated:>=2025-08-08")
        assert("last 90 days is a quarter back",
               terms(GitHubQuery(age: .quarter), now: noon)
                   == "is:pr is:open (involves:@me OR review-requested:@me) updated:>=2025-06-09")
        assert("…and it goes after the repository, not instead of it",
               terms(GitHubQuery(repo: "apple/swift", age: .week), now: noon)
                   == "is:pr is:open (involves:@me OR review-requested:@me) repo:apple/swift updated:>=2025-08-31")
        // The day is counted in UTC: a minute past midnight in Auckland is still yesterday
        // to GitHub, and a folder that quietly held a day more or less depending on where
        // the user is, is a folder nobody could describe.
        assert("the day is GitHub's, not the machine's",
               day(Date(timeIntervalSince1970: 1_757_289_540), minus: 0) == "2025-09-07")
        // Both sides of midnight GMT, because a `Calendar.current` here would be wrong in
        // opposite directions east and west of it and one fixture would let half of that
        // through: 23:59 UTC is already tomorrow in Auckland, 00:00:30 UTC is still
        // yesterday in New York.
        assert("…on both sides of it",
               day(Date(timeIntervalSince1970: 1_757_203_230), minus: 0) == "2025-09-07")
        assert("…and a month boundary is a real calendar's",
               day(Date(timeIntervalSince1970: 1_740_960_000), minus: 30) == "2025-02-01")
        assert("every age says how far back it goes",
               GitHubQuery.Age.allCases.map(\.days) == [7, 30, 90]
                   && GitHubQuery.Age.allCases.allSatisfy { !$0.title.isEmpty })

        // The rows arrive already named.
        var named = GitHub.plan(have: [], want: ["https://github.com/a/b/pull/1"], closing: [])
        named.titles = ["https://github.com/a/b/pull/1": "Fix the thing"]
        assert("a row arrives wearing its pull request's title, not New Tab",
               named.titles[named.add[0]] == "Fix the thing")

        // The reply.
        let body = Data("""
        {"total_count": 2, "items": [
          {"html_url": "https://github.com/apple/swift/pull/1", "title": "One", "draft": false,
           "number": 1, "repository_url": "https://api.github.com/repos/apple/swift"},
          {"html_url": "https://github.com/apple/swift/pull/2", "title": "Two", "draft": true,
           "number": 2, "repository_url": "https://api.github.com/repos/apple/swift"}]}
        """.utf8)
        let prs = decode(body) ?? []
        assert("a search reply decodes to its pull requests", prs.count == 2)
        assert("…with their pages", prs.first?.url == "https://github.com/apple/swift/pull/1")
        assert("…their titles and numbers", prs.first?.title == "One" && prs.last?.number == 2)
        assert("…which of them is a draft", prs.first?.draft == false && prs.last?.draft == true)
        assert("…and the repository they are in", prs.first?.repo == "apple/swift")
        assert("a pull request with no draft flag is not one",
               decode(Data("""
               {"items": [{"html_url": "https://github.com/o/r/pull/3", "title": "t", "number": 3}]}
               """.utf8))?.first?.draft == false)
        assert("no pull requests is an answer", decode(Data(#"{"items": []}"#.utf8))?.isEmpty == true)
        assert("…and is not the same as no reply", decode(Data("not json".utf8)) == nil)
        assert("an error body is not a search reply",
               decode(Data(#"{"message": "Bad credentials"}"#.utf8)) == nil)
        assert("GET /user is read for the login",
               login(Data(#"{"login": "octocat", "id": 1}"#.utf8)) == "octocat")
        assert("…and nothing else answers it", login(Data(#"{"id": 1}"#.utf8)) == nil)

        // What a status code means.
        assert("200 is no trouble", trouble(status: 200) == nil)
        assert("401 is the token when GitHub says it is",
               trouble(status: 401, message: "Bad credentials") == .unauthorised)
        assert("…but a 401 nobody signed is only a 401: a proxy does not get to delete a token",
               trouble(status: 401) == .refused(401)
                   && trouble(status: 401, message: "Authentication required by proxy") == .refused(401))
        assert("403 without rate-limit evidence is an access denial",
               trouble(status: 403) == .forbidden)
        assert("403 with exhausted quota and 429 are rate limits",
               trouble(status: 403, remaining: "0") == .rateLimited && trouble(status: 429) == .rateLimited)
        assert("secondary 403 rate limits are recognized by headers or message",
               trouble(status: 403, retryAfter: "60") == .rateLimited
                   && trouble(status: 403, message: "You have exceeded a secondary rate limit") == .rateLimited)
        assert("SSO denial is not reported as an expired token or a rate limit",
               trouble(status: 403, remaining: "4000", message: "Resource protected by organization SAML enforcement") == .forbidden)
        // Seen against the live API: a repository the token cannot look inside comes back
        // 422 with "the listed users and repositories cannot be searched", not 404.
        assert("422 is a repository this token cannot search", trouble(status: 422) == .badQuery)
        assert("anything else is reported with its number", trouble(status: 500) == .refused(500))
        let clock = Date(timeIntervalSince1970: 1_000_000)
        assert("a rate limit waits as long as Retry-After says",
               rateLimitResume(retryAfter: "120", reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(120))
        assert("…and an exhausted quota until GitHub's reset",
               rateLimitResume(retryAfter: nil, reset: "1000300", remaining: "0", now: clock) == clock.addingTimeInterval(300))
        assert("…and a limit with no timing a minute",
               rateLimitResume(retryAfter: nil, reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(60)
                   && rateLimitResume(retryAfter: "soon", reset: "1000300", remaining: "12", now: clock) == clock.addingTimeInterval(60))
        assert("…and a reset already past, or a day away, is neither trusted nor obeyed",
               rateLimitResume(retryAfter: nil, reset: "999000", remaining: "0", now: clock) == clock.addingTimeInterval(60)
                   && rateLimitResume(retryAfter: "86400", reset: nil, remaining: nil, now: clock) == clock.addingTimeInterval(3600))
        assert("every trouble says something", [GitHub.Trouble.unauthorised, .rateLimited,
                                                .badQuery, .refused(500),
                                                .offline].allSatisfy { !$0.says.isEmpty })

        // A row is its pull request, and everything under it.
        let pr = "https://github.com/apple/swift/pull/1"
        assert("the pull request's own page is its row", row(pr, isFor: pr))
        assert("so is Files changed", row(pr + "/files", isFor: pr))
        assert("…and a commit inside it", row(pr + "/commits/abc", isFor: pr))
        assert("…and an anchor to a comment", row(pr + "#issuecomment-1", isFor: pr))
        assert("…and a query on it", row(pr + "?w=1", isFor: pr))
        assert("a different pull request is not", !row(pr, isFor: pr + "0"))
        assert("…not even one whose number starts the same",
               !row("https://github.com/apple/swift/pull/10", isFor: pr))

        // The reconcile.
        let a = "https://github.com/o/n/pull/1", b = "https://github.com/o/n/pull/2"
        let c = "https://github.com/o/n/pull/3"
        var p = plan(have: [], want: [a, b], closing: [])
        assert("an empty folder takes every pull request", p.add == [a, b])
        assert("…in the order the search returned them", p.order == [a, b])
        assert("…and closes nothing", p.remove.isEmpty && p.closing.isEmpty)
        p = plan(have: [a, b], want: [a, b], closing: [])
        assert("a folder already holding them all does nothing", !p.changesRows)
        assert("…and keeps its rows", p.order == [a, b])
        p = plan(have: [b, a], want: [a, b], closing: [])
        assert("the search's order is the folder's order", p.order == [a, b])
        assert("…which is not a row change", !p.changesRows)
        p = plan(have: [a], want: [a, b, c], closing: [])
        assert("a new pull request is added where the search put it",
               p.add == [b, c] && p.order == [a, b, c])
        p = plan(have: [a, b], want: [a], closing: [])
        assert("a pull request that has gone does not take its row with it at once",
               p.remove.isEmpty && p.closing == [b])
        assert("…the row says goodbye at the bottom of the folder", p.order == [a, b])
        p = plan(have: [a, b], want: [a], closing: [b])
        assert("…and goes on the next refresh", p.remove == [b] && p.order == [a])
        p = plan(have: [a, pr + "/files"], want: [a], closing: [])
        assert("a row you navigated inside is still its pull request's row",
               p.closing == [pr + "/files"])
        p = plan(have: [a + "/files"], want: [a], closing: [])
        assert("…and is not added a second time", p.add.isEmpty && p.order == [a + "/files"])
        p = plan(have: [a + "/files"], want: [], closing: [a])
        assert("a goodbye is recognised through the sub-page too", p.remove == [a + "/files"])
        p = plan(have: [], want: [a, a, b], closing: [])
        assert("the same pull request twice is one row", p.add == [a, b])
        p = plan(have: [a], want: [], closing: [])
        assert("an empty search empties the folder, one goodbye at a time",
               p.closing == [a] && p.order == [a])

        // A live folder is still a folder. Which rows are its own is written down, and the
        // reconcile only ever names those: a page the user dragged into one is not in `have`
        // and so cannot come out of `plan` — not to be closed, not to be reordered.
        let note = "https://notion.so/plan"
        let inFolder = [a, note, b, c]
        var have = mine(inFolder, owned: [a, b])
        assert("a page dragged into a live folder is not one of its rows", have == [a, b])
        assert("…nor is a pull request the user put there by hand",
               !have.contains(c))
        assert("a folder that has never refreshed owns nothing, and so takes nothing",
               mine(inFolder, owned: []).isEmpty)
        assert("a row navigated somewhere else stops being the folder's",
               mine([note], owned: [a]).isEmpty)
        assert("…while a row navigated inside its own pull request stays it",
               mine([a + "/files"], owned: [a]) == [a + "/files"])
        assert("a second copy of the same row is named once (applyLive closes it)",
               mine([a, a, b], owned: [a, b]) == [a, b])
        p = plan(have: have, want: [a, b], closing: [])
        assert("…so a refresh that changes nothing changes nothing", !p.changesRows)
        p = plan(have: have, want: [], closing: [a, b])
        assert("…and even a refresh that empties the folder never names them",
               p.remove == [a, b] && !p.remove.contains(note) && !p.order.contains(note)
                   && !p.remove.contains(c) && !p.order.contains(c))

        // Taking a row out. The whole of the bug this exists for: unpin, drag out or archive
        // a pull request's row and the next refresh finds the pull request still open, sees
        // no row for it, and puts it straight back.
        assert("a row the folder put here and that is gone is one the user took out",
               dismissed(previous: [], owned: [a, b], have: [a], want: [a, b]) == [b])
        // The folder stops owning what it stops showing, so the second refresh has only the
        // written-down list to go on — which is the whole reason it is written down.
        assert("…and stays hidden while the pull request is still open, owned or not",
               dismissed(previous: [b], owned: [a], have: [a], want: [a, b]) == [b])
        assert("a folder holding everything it is owed hides nothing",
               dismissed(previous: [], owned: [a, b], have: [a, b], want: [a, b]).isEmpty)
        assert("a row navigated inside its own pull request is still here",
               dismissed(previous: [], owned: [a], have: [a + "/files"], want: [a]).isEmpty)
        // A pull request the user dragged in by hand: the folder does not own its row, so
        // dragging it out again is nothing to do with the folder and hides nothing. The
        // folder is left owing it a row, and puts one there on the next refresh.
        assert("a pull request the folder never owned is not one the user took out",
               dismissed(previous: [], owned: [a], have: mine([a], owned: [a]),
                         want: [a, c]).isEmpty)
        assert("a pull request that has closed is forgotten, not hidden forever",
               dismissed(previous: [b], owned: [a], have: [a], want: [a]).isEmpty)
        assert("…so reopening it makes it news again",
               dismissed(previous: [], owned: [a], have: [a], want: [a, b]).isEmpty)
        // A row on its goodbye: the folder owns it, it is still here, and the search has
        // stopped asking for it. It is on its way out because the pull request closed, which
        // is not the user taking it out — and the pull request they *had* hidden goes with
        // the search that dropped it.
        assert("a row on its way out is not a row taken out",
               dismissed(previous: [c], owned: [a, b], have: [a, b], want: [a]).isEmpty)
        // The same row, one refresh later, held back because the user is looking at it: it
        // sits in `closing` waiting its turn and is still nothing to do with hiding.
        assert("…nor is one held back because the user is looking at it",
               plan(have: [a, b], want: [a], closing: [b]).remove == [b]
                   && dismissed(previous: [b], owned: [a, b], have: [a, b], want: [a]).isEmpty)
        assert("…while one the folder owns and the search still wants, with no row here to "
                   + "show for it, is exactly one taken out",
               dismissed(previous: [c], owned: [a, b], have: [a], want: [a, b, c]) == [c, b])
        assert("nothing is hidden twice, however many refreshes see it gone",
               dismissed(previous: [b], owned: [a, b], have: [a], want: [a, b]) == [b])
        assert("what was hidden stays at the front, and the new ones follow in search order",
               dismissed(previous: [c], owned: [a, b, c], have: [], want: [a, b, c])
                   == [c, a, b])
        // What the folder then asks for. The plan never hears about a hidden pull request,
        // so there is nothing to add, nothing to order and nothing to close.
        let hidden = dismissed(previous: [], owned: [a, b], have: [a], want: [a, b])
        p = plan(have: [a], want: [a, b].filter { !hidden.contains($0) }, closing: [])
        assert("the plan is given the search minus what was taken out",
               p.add.isEmpty && p.order == [a] && !p.changesRows)
        // Reconciliation can observe different intermediate row lists. Hidden anywhere
        // stays hidden for the folder regardless of the order those lists were read.
        let unpinned = dismissed(previous: [], owned: [a, b], have: [a], want: [a, b])
        let untouched = dismissed(previous: [], owned: [a, b], have: [a, b], want: [a, b])
        assert("a window is only ever asked about the rows it holds",
               unpinned == [b] && untouched.isEmpty)
        assert("…and the folder writes down the union, in whichever order it asked",
               Set(unpinned).union(untouched).sorted() == [b]
                   && Set(untouched).union(unpinned).sorted() == [b])
        p = plan(have: [a, b], want: [a, b].filter { !untouched.contains($0) }, closing: [])
        assert("the window that still has the row does not lose it on this refresh",
               !p.changesRows && p.order == [a, b])
        p = plan(have: [a], want: [a, b].filter { !unpinned.contains($0) }, closing: [])
        assert("…and the window it was taken out of does not get it back", p.add.isEmpty)
        // `have` is built from the page each row *stands for* (`rowURL` → `Tab.pinnedURL`),
        // so a row browsed off github is still in it and still the folder's; only a row
        // taken out of the folder is missing. That `pinnedURL` survives a wander is the
        // pin-home block's to prove (Passwords.swift); here, that the rule reads the two apart.
        assert("a live row browsed somewhere else is still one of the folder's, by the pull request it stands for",
               mine([a], owned: [a]) == [a]
                   && dismissed(previous: [], owned: [a], have: [a], want: [a]).isEmpty)
        assert("…and only a row taken out of the folder hides its pull request",
               dismissed(previous: [], owned: [a], have: [], want: [a]) == [a])

        // The relaunch. Ownership rides with the folder, so what a window comes back to is
        // what it wrote down — and a pull request page put in the folder by hand is still
        // not the folder's, however much it looks like one of its rows.
        var live = makeFolder("Review Requested", live: .github(GitHubQuery()), owned: [a, b])
        let shape = Pins(entries: [.init(row: .folder(live), parent: nil)]
                         + inFolder.map { Pins.Entry(row: .tab($0), parent: live.id) })
        let back = try? JSONDecoder().decode(Pins.self, from: JSONEncoder().encode(shape))
        live = back?.folder(live.id) ?? makeFolder("lost")
        assert("a live folder comes back knowing which rows are its own", live.owned == [a, b])
        have = mine(back?.children(of: live.id) ?? [], owned: live.owned ?? [])
        assert("…so a hand-added pull request row survives the relaunch", have == [a, b])
        p = plan(have: have, want: [], closing: [a, b])
        assert("…and the first refresh after it still cannot touch that row",
               p.remove == [a, b] && !p.order.contains(c))
        let old = try? JSONDecoder().decode(Folder.self, from: Data("""
        {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder", "collapsed": false}
        """.utf8))
        assert("a folder saved before any of this owns nothing", old?.owned?.isEmpty ?? true)
        assert("…and has hidden nothing either", old?.dismissed?.isEmpty ?? true)
        assert("a folder saved before the hidden list still reads",
               (try? JSONDecoder().decode(Folder.self, from: Data("""
               {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder",
                "collapsed": false, "owned": ["\(a)"]}
               """.utf8)))?.owned == [a])
        // The same reason `owned` is an Optional, one field along: a query saved before
        // "Active in" existed has no `age` key, and a non-optional would take the folder,
        // the Space and the whole Pinned section down with it.
        assert("a query saved before Active in existed means any time",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "assigned"}"#.utf8)))?.age == nil)
        assert("…and still knows what it tracks",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "assigned"}"#.utf8)))?.filter
                   == .assigned)
        let mine = try? JSONEncoder().encode(GitHubQuery(filter: .onMyRepos, repo: "a/b", age: .week))
        assert("On My Repos survives the trip to disk",
               mine.flatMap { try? JSONDecoder().decode(GitHubQuery.self, from: $0) }
                   == GitHubQuery(filter: .onMyRepos, repo: "a/b", age: .week))
        assert("…and reaches an older build as a filter it already knows",
               (mine.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any])?["filter"]
                   as? String == "involved")
        assert("a filter from a newer build reads as Involving Me, not as a broken Space",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "fromTheFuture"}"#.utf8)))?.filter
                   == .involved)
        assert("an age survives the trip to disk",
               (try? JSONDecoder().decode(GitHubQuery.self, from: JSONEncoder()
                   .encode(GitHubQuery(age: .quarter))))?.age == .quarter)
        assert("check dots are on for a query saved before they existed",
               (try? JSONDecoder().decode(GitHubQuery.self,
                                          from: Data(#"{"filter": "assigned"}"#.utf8)))?.checks == true)
        assert("…and turning them off survives the trip to disk",
               (try? JSONDecoder().decode(GitHubQuery.self, from: JSONEncoder()
                   .encode(GitHubQuery(checks: false))))?.checks == false)
        let checked = [GitHub.PR(url: "https://github.com/a/b/pull/1", title: "", draft: false, repo: "a/b", number: 1),
                       GitHub.PR(url: "https://github.com/a/b/pull/2", title: "", draft: false, repo: "a/b", number: 2),
                       GitHub.PR(url: "https://github.com/c/d/pull/3", title: "", draft: false, repo: "c\"d", number: 3)]
        let rollupQuery = GitHub.checksQuery(checked)
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }?["query"] ?? ""
        assert("one GraphQL query asks each pull request's check rollup by alias",
               rollupQuery.contains(#"p0: repository(owner: "a", name: "b") { pullRequest(number: 1)"#)
                   && rollupQuery.contains("p1: repository") && rollupQuery.contains("statusCheckRollup"))
        assert("…and an unvalidated repository never reaches it", !rollupQuery.contains("p2:"))
        let rollups = GitHub.checks(Data(#"""
            {"data": {"p0": {"pullRequest": {"commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "PENDING"}}}]}}},
                      "p1": {"pullRequest": {"commits": {"nodes": [{"commit": {"statusCheckRollup": null}}]}}},
                      "p2": null}, "errors": [{"message": "no"}]}
            """#.utf8), for: checked)
        assert("a rollup reply becomes dots by pull request, and a missing rollup is no dot",
               rollups == ["https://github.com/a/b/pull/1": .pending])
        assert("check states fold to GitHub's three colours",
               GitHub.Checks(rollup: "ERROR") == .failing && GitHub.Checks(rollup: "SUCCESS") == .passing
                   && GitHub.Checks(rollup: "PENDING") == .pending && GitHub.Checks(rollup: "EXPECTED") == nil)
        assert("and so does the hidden list",
               (try? JSONDecoder().decode(Folder.self, from: JSONEncoder()
                   .encode(makeFolder("Live", dismissed: [a]))))?.dismissed == [a])

        // The page you are reading. A refresh has exactly one reason to want at `current`
        // — closing the tab that is on it — and this is where that reason goes away.
        p = plan(have: [a, b], want: [], closing: [a, b])
        var showing = removing(p, showing: [a])
        assert("the row the user is looking at is not the one that goes", showing.remove == [b])
        assert("…it is held instead, so the folder still owns it and still says goodbye",
               showing.held == [a])
        showing = removing(p, showing: [a, b])
        assert("…and a whole folder on screen loses no rows at all",
               showing.remove.isEmpty && showing.held == [a, b])
        showing = removing(p, showing: [])
        assert("…while nothing on screen holds nothing back",
               showing.remove == [a, b] && showing.held.isEmpty)
        showing = removing(plan(have: [a], want: [a], closing: []), showing: [a])
        assert("…and a refresh that removes nothing has nothing to hold",
               showing.remove.isEmpty && showing.held.isEmpty)

        // The floor.
        let now = Date()
        assert("a folder that has never refreshed is due",
               due(last: nil, now: now, every: LiveFolders.minimum))
        assert("one refreshed a moment ago is not",
               !due(last: now.addingTimeInterval(-5), now: now, every: LiveFolders.minimum))
        assert("one refreshed longer ago than the floor is",
               due(last: now.addingTimeInterval(-LiveFolders.minimum - 1), now: now,
                   every: LiveFolders.minimum))
        assert("the floor is under the timer, not over it", LiveFolders.minimum < LiveFolders.interval)

        // The folder itself: a source survives the trip to disk, and a folder from before
        // live folders existed still reads.
        var pins = Pins()
        let folder = pins.newFolder(named: "Review Requested")!
        pins.edit(folder: folder.id) { $0.live = .github(GitHubQuery(filter: .assigned,
                                                                     repo: "apple/swift")) }
        if let data = try? JSONEncoder().encode(pins),
           let back = try? JSONDecoder().decode(Pins.self, from: data) {
            assert("a live folder survives a codable round-trip", back == pins)
            assert("…carrying what it tracks",
                   back.folder(folder.id)?.live == .github(GitHubQuery(filter: .assigned,
                                                                       repo: "apple/swift")))
        } else {
            assert("a live folder survives a codable round-trip", false)
        }
        assert("a folder saved before live folders existed is an ordinary one",
               (try? JSONDecoder().decode(Folder.self, from: Data("""
               {"id": "\(UUID().uuidString)", "name": "Work", "icon": "folder", "collapsed": false}
               """.utf8)))?.live == nil)
        assert("an ordinary folder is not live", makeFolder("Work").live == nil)
        // The strip stays sectioned when a folder fills itself: a pinned row inserted past
        // the Today run is what breaks ⌘1…9, ⌃⇥ and the next drag's clamp.
        assert("a new pinned row lands in the Pinned run, not on the end of the strip",
               TabStore.clampedDestination(others: [.favourite, .pinned, .today, .today],
                                           moving: .pinned, to: 4) == 2)
        assert("…even when the strip is all Today tabs",
               TabStore.clampedDestination(others: [.today, .today], moving: .pinned, to: 2) == 0)
        assert("…and a folder filling an empty window still puts it first",
               TabStore.clampedDestination(others: [], moving: .pinned, to: 0) == 0)

        assert("a live folder is named after what it tracks",
               LiveSource.github(GitHubQuery(filter: .mentioned)).title == "Mentioning Me")

        // MARK: Signing in

        // What the click does. The one branch that decides whether a user is ever shown a
        // token field at all, and the reason a release build never is.
        assert("signed in, New Live Folder makes the folder and asks nothing",
               LiveFolders.route(signedIn: true, hasSecret: true) == .create)
        assert("…however the token got there",
               LiveFolders.route(signedIn: true, hasSecret: false) == .create)
        assert("signed out, a build with the secret sends you to GitHub",
               LiveFolders.route(signedIn: false, hasSecret: true) == .connect)
        assert("…and one without it falls back to the sheet",
               LiveFolders.route(signedIn: false, hasSecret: false) == .sheet)
        // The four rows above are the whole table, so they already say what has to hold for
        // *both* builds: no build sends anyone to a consent page it could not finish, and
        // none asks a signed-in user for a token it already has. Deliberately not compared
        // against `OAuthSecret.github`: these same checks run against the packaged app in
        // the release workflow, after the client secret has been substituted in, so
        // anything that restates the build's own answer back to it proves nothing.

        // The folder that click makes.
        assert("Arc's one live folder is called Pull Requests",
               LiveFolders.pullRequests == "Pull Requests")
        assert("…and holds every pull request you are part of, everywhere",
               LiveFolders.defaultQuery.filter == .involved
                   && LiveFolders.defaultQuery.repo == nil)
        assert("…which is one search, no repository qualifier",
               terms(LiveFolders.defaultQuery) == "is:pr is:open (involves:@me OR review-requested:@me)")
        assert("…and your own pull requests are in it, which review requests alone never were",
               GitHubQuery.Filter.involved.qualifier == "involves:@me"
                   && GitHubQuery.Filter.reviewRequested.qualifier == "review-requested:@me")

        // The consent page.
        let state = GitHubOAuth.newState(), verifier = GitHubOAuth.newVerifier()
        let authorize = GitHubOAuth.authorize(state: state, verifier: verifier)
        let sentItems = URLComponents(url: authorize ?? URL(fileURLWithPath: "/"),
                                      resolvingAgainstBaseURL: false)?.queryItems ?? []
        func asked(_ name: String) -> String? { sentItems.first { $0.name == name }?.value }
        assert("the sign-in goes to GitHub's authorize page",
               authorize?.absoluteString.hasPrefix("https://github.com/login/oauth/authorize?")
                   == true)
        assert("…as this app", asked("client_id") == "Ov23liQ1Plm1UJ9nIlWd")
        assert("…asking for the scope a private pull request needs", asked("scope") == "repo")
        assert("…carrying the state the reply has to come back with", asked("state") == state)
        assert("…and the redirect only this browser can answer",
               asked("redirect_uri") == "vane://oauth/github")
        assert("PKCE uses the RFC 7636 S256 vector",
               GitHubOAuth.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
                   == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        assert("the request sends a fresh S256 challenge without the verifier",
               asked("code_challenge_method") == "S256"
                   && asked("code_challenge") == GitHubOAuth.challenge(verifier)
                   && asked("code_verifier") == nil && verifier.count == 43
                   && verifier != GitHubOAuth.newVerifier())
        assert("the state is unguessable and used once",
               GitHubOAuth.newState() != GitHubOAuth.newState() && state.count > 16)

        // The reply, which arrives as a navigation and is read before anything else can see
        // it. Every one of these is a url a page could put in front of the browser.
        func reply(_ raw: String) -> GitHubOAuth.Redirect {
            GitHubOAuth.read(URL(string: raw)!, expecting: state)
        }
        assert("a code with the right state is the sign-in",
               reply("vane://oauth/github?code=abc123&state=\(state)") == .code("abc123"))
        assert("…whichever order the parameters arrive in",
               reply("vane://oauth/github?state=\(state)&code=abc123") == .code("abc123"))
        assert("a code with somebody else's state is refused",
               reply("vane://oauth/github?code=abc123&state=nope") == .mismatched)
        assert("…and so is one with no state at all",
               reply("vane://oauth/github?code=abc123") == .mismatched)
        assert("…and a state with no code is nothing to trade",
               reply("vane://oauth/github?state=\(state)") == .mismatched)
        assert("a redirect arriving with no sign-in in flight is refused",
               GitHubOAuth.read(URL(string: "vane://oauth/github?code=a&state=b")!,
                                expecting: nil) == .mismatched)
        assert("saying no on GitHub's page is a denial, not a failure",
               reply("vane://oauth/github?error=access_denied&state=\(state)") == .denied)
        // `?error=` takes no code and no client secret to write, so it is the cheapest thing
        // for a page to aim at this redirect. Read after the state, or a page could spend a
        // sign-in the user is in the middle of and put GitHub's name on the toast.
        assert("…but a refusal is only the user's answer when it carries the state",
               reply("vane://oauth/github?error=access_denied") == .mismatched)
        assert("…and one with somebody else's state is refused like any other",
               reply("vane://oauth/github?error=access_denied&state=nope") == .mismatched)
        assert("another vane: url is not this handshake",
               reply("vane://something/else?code=abc123&state=\(state)") == .notOurs)
        assert("…nor is one on the right host but the wrong path",
               reply("vane://oauth/gitlab?code=abc123&state=\(state)") == .notOurs)
        assert("…nor is a page pretending to be the redirect over https",
               reply("https://oauth/github?code=abc123&state=\(state)") == .notOurs)
        assert("the redirect is recognised by host and path together",
               GitHubOAuth.isRedirect(URL(string: "vane://oauth/github")!)
                   && !GitHubOAuth.isRedirect(URL(string: "vane://oauth")!))

        // Where the reply is allowed to arrive. `decidePolicyFor` sees every `vane:`
        // navigation in every tab and every frame of every page the user has open; only one
        // of them is this sign-in coming back, and the rest are answered with nothing — no
        // toast, no closed tab, no sign-in cancelled.
        let consentTab = UUID(), otherTab = UUID()
        assert("the redirect counts in the consent page's own tab",
               LiveFolders.accepts(tabID: consentTab, pending: consentTab, isMainFrame: true))
        assert("…and nowhere else: an unrelated tab redirecting to vane: is ignored",
               !LiveFolders.accepts(tabID: otherTab, pending: consentTab, isMainFrame: true))
        assert("…nor may an iframe on the consent page speak for it",
               !LiveFolders.accepts(tabID: consentTab, pending: consentTab, isMainFrame: false))
        assert("…and with no sign-in in flight nothing is the redirect",
               !LiveFolders.accepts(tabID: consentTab, pending: nil, isMainFrame: true))

        // A second "New Live Folder…" while the consent page is still up. Another tab would
        // mean another `state`, which voids the page the user is already looking at.
        assert("with nothing in flight, the click opens the consent page",
               LiveFolders.consent(pending: nil, open: [otherTab]) == .open)
        assert("…with one up, it shows the tab that is already there",
               LiveFolders.consent(pending: consentTab, open: [otherTab, consentTab])
                   == .show(consentTab))
        assert("…and once that tab has been closed, it starts a fresh sign-in",
               LiveFolders.consent(pending: consentTab, open: [otherTab]) == .open)

        // The exchange. A fake secret: the real one is never in this repository and is not
        // in this process either, on any build a developer runs.
        let post = GitHubOAuth.exchange(code: "abc123", secret: "s3cr3t", verifier: verifier)
        let sent = post.flatMap { $0.httpBody }.flatMap { String(data: $0, encoding: .utf8) }
        assert("the code is traded at GitHub's token endpoint",
               post?.url?.absoluteString == "https://github.com/login/oauth/access_token")
        assert("…with a POST", post?.httpMethod == "POST")
        assert("…asking for json rather than form encoding",
               post?.value(forHTTPHeaderField: "Accept") == "application/json")
        assert("…as a form body, which is what that endpoint takes",
               post?.value(forHTTPHeaderField: "Content-Type")
                   == "application/x-www-form-urlencoded")
        assert("…carrying the four things GitHub asks for, in order",
               sent == "client_id=Ov23liQ1Plm1UJ9nIlWd&client_secret=s3cr3t&code=abc123"
                   + "&redirect_uri=vane://oauth/github&code_verifier=" + verifier)
        assert("a token comes back out of the answer",
               GitHubOAuth.token(Data(#"{"access_token": "gho_x", "scope": "repo"}"#.utf8))
                   == "gho_x")
        // GitHub answers 200 for a code that has already been used, so the body is the only
        // thing that says whether this worked.
        assert("…and a refusal is not a token, however healthy the status code",
               GitHubOAuth.token(Data(#"{"error": "bad_verification_code"}"#.utf8)) == nil)
        assert("…nor is an empty one",
               GitHubOAuth.token(Data(#"{"access_token": ""}"#.utf8)) == nil)

        // The scheme itself. It must reach neither WebKit nor macOS: `decidePolicyFor`
        // cancels every `vane:` navigation, nothing is ever handed to LaunchServices for
        // one, and a `vane:` url arriving from another app through GetURL is refused.
        assert("vane: is Vane's own, not another app's",
               !ExternalApps.isExternal("vane") && ExternalApps.isOwn("VANE"))
        assert("…so nothing offers to open it in an app",
               ExternalApps.decision(remembered: false, host: "evil.example", scheme: "vane")
                   == .refuse)
        assert("…and it is not a scheme WebKit is asked to load either",
               !ExternalApps.webSchemes.contains(ExternalApps.ownScheme))

        out += LiveCredentialCache.check()
        out += LiveSource.storageCheck()
        out += Feeds.check()
        return out
    }
}

/// The shape an older build decodes a folder with: `live` is the only source it knows, and
/// `.github` the only case. A new kind must come through it as a plain folder.
private struct OldFolder: Codable {
    enum OldSource: Codable { case github(GitHubQuery) }
    var id: UUID
    var name: String
    var live: OldSource?
}

extension LiveSource {
    static func storageCheck() -> [(String, Bool)] {
        func json(_ source: LiveSource?) -> Data? {
            var f = Folder(id: UUID(), name: "x")
            f.live = source
            return try? JSONEncoder().encode(f)
        }
        func old(_ source: LiveSource) -> OldFolder? {
            json(source).flatMap { try? JSONDecoder().decode(OldFolder.self, from: $0) }
        }
        func roundTrip(_ source: LiveSource) -> LiveSource? {
            json(source).flatMap { try? JSONDecoder().decode(Folder.self, from: $0) }?.live
        }
        // iCloud merges a folder key by key and never removes one: what this Mac had, with
        // every key the other Mac sent laid over it.
        func synced(from local: LiveSource, to remote: LiveSource) -> LiveSource? {
            let id = UUID()
            func fields(_ s: LiveSource) -> [String: Data]? {
                var f = Folder(id: id, name: "x"); f.live = s
                return try? ICloudItem.encodedFields(f)
            }
            guard let mine = fields(local), let theirs = fields(remote) else { return nil }
            let merged = mine.merging(theirs) { _, remote in remote }
            let object = merged.compactMapValues { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
            return (try? JSONSerialization.data(withJSONObject: object))
                .flatMap { try? JSONDecoder().decode(Folder.self, from: $0) }?.live
        }
        let feed = LiveSource.feed(FeedSource(url: "https://ex.com/feed.xml", site: "Ex"))
        let issues = LiveSource.issues(GitHubQuery(filter: .assigned))
        var oldPR = false
        if case .github? = old(.github(GitHubQuery()))?.live { oldPR = true }
        let future = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"x","icon":"folder","collapsed":false,"liveSource":{"linear":{}}}"#
        let futureFolder = try? JSONDecoder().decode(Folder.self, from: Data(future.utf8))
        var switched = Folder(id: UUID(), name: "x")
        switched.live = .github(GitHubQuery())
        switched.live = issues
        let switchedJSON = (try? JSONEncoder().encode(switched))
            .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        return [
            ("an issues folder reads as a plain folder on an older build",
             old(issues) != nil && old(issues)?.live == nil),
            ("a feed folder reads as a plain folder on an older build",
             old(feed) != nil && old(feed)?.live == nil),
            ("a pull-request folder keeps the key older builds read", oldPR),
            ("new kinds round-trip", roundTrip(issues) == issues && roundTrip(feed) == feed
                && roundTrip(.github(GitHubQuery())) == .github(GitHubQuery())),
            ("an unknown future kind decodes as no source, not a failure",
             futureFolder != nil && futureFolder?.live == nil),
            ("another Mac's switch to issues wins over this Mac's stale pull-request key",
             synced(from: .github(GitHubQuery()), to: issues) == issues),
            ("…and a switch back to pull requests wins over a stale new-kind key",
             synced(from: issues, to: .github(GitHubQuery())) == .github(GitHubQuery())),
            ("switching pull requests to issues leaves no old key behind",
             switchedJSON?["live"] is NSNull && switchedJSON?["liveSource"] is [String: Any]
                && switched.live == issues),
        ]
    }
}
