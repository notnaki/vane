import vane
import VaneAI
import VaneCore
import VaneDevices
import VaneEasel
import VaneImport
import VaneLiveFolders
import VanePasswords
import VaneSync
import VaneUpdater
import VaneTools
import AppKit
import LocalAuthentication
import Security
import WebKit

/// `vane selfcheck` — the in-app checks for history storage, password CSV import and the
/// `check()` tables registered below. Fails loudly if any of them breaks.
@MainActor package enum SelfCheck {
    /// Offline checks only: no keychain ACL, no window server, no WebKit page. `--pure` is
    /// still accepted, because CI and the docs pass it.
    package static func run() -> Never {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print((ok ? "  ok    " : "  FAIL  ") + name)
            if !ok { failures += 1 }
        }
        // Print the tally, take this run's own defaults suite with it, and go. `VANE_DATA_DIR`
        // gets a suite of its own (see `UserDefaults.vane`), and a check run is not a user
        // whose preferences should outlive it. Only here: the app itself must never delete
        // that suite, because a real instance on a data dir wants its settings back next launch.
        func finish(_ label: String) -> Never {
            print(failures == 0 ? "\n\(label)" : "\n\(failures) FAILED")
            if let dir = Store.overrideDirectory {
                UserDefaults.dropScratchSuite(UserDefaults.suiteName(forDataDir: dir))
            }
            UserDefaults.sweepScratchSuites()
            exit(failures == 0 ? 0 : 1)
        }

        print("store")
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-selfcheck-\(ProcessInfo.processInfo.processIdentifier).db")
        try? FileManager.default.removeItem(at: dir)
        let store = Store(path: dir.path)
        let urlA = URL(string: "https://example.com/a")!
        let urlB = URL(string: "https://example.com/b")!
        store.record(urlA, title: "")
        store.retitle(urlA, title: "Alpha")
        store.record(urlA, title: "Alpha")
        store.record(urlB, title: "Beta")
        check("visits collapse to one row per url", store.recent().count == 2)
        check("title backfills onto an untitled visit", store.recent().first { $0.url == urlA.absoluteString }?.title == "Alpha")
        check("suggest ranks the more-visited url first", store.suggest("example").first?.url == urlA.absoluteString)
        check("a one-character query suggests nothing", store.suggest("e").isEmpty)
        check("bookmark toggles on", store.toggleBookmark(urlB, title: "Beta") == true)
        check("bookmark reads back", store.isBookmarked(urlB))
        check("bookmarked url sorts above history", store.suggest("example").first?.bookmarked == true)
        check("bookmarked url is not also listed as history", store.suggest("example").count == 2)
        check("bookmark toggles off", store.toggleBookmark(urlB, title: "Beta") == false)
        // A literal % in a stored title must not turn the query into a match-everything wildcard.
        store.record(URL(string: "https://example.com/pct")!, title: "100% pure")
        check("LIKE wildcards in the query are escaped", store.suggest("100%").count == 1)
        // Bulk path: real timestamps, not insertion order. Clear first — the rows above are
        // stamped Date.now and would outrank any fixture date.
        store.clearHistory()
        let old = Date(timeIntervalSince1970: 1_000_000)
        let new = Date(timeIntervalSince1970: 2_000_000)
        store.record([(URL(string: "https://old.example")!, "Old", old),
                      (URL(string: "https://new.example")!, "New", new)])
        let ordered = store.recent().prefix(2).map(\.url)
        check("bulk insert keeps real visit dates, not insertion order",
              ordered.first == "https://new.example")

        check("bulk bookmarks add", store.addBookmarks([(urlA, "Alpha"), (urlB, "Beta")]) == 2)
        check("re-importing bookmarks adds nothing and deletes nothing",
              store.addBookmarks([(urlA, "Alpha"), (urlB, "Beta")]) == 0 && store.bookmarks().count == 2)

        // What the History window reads: every visit with its own time, searchable, and a
        // single line deletable without taking the other visits to that page with it.
        store.clearHistory()
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        store.record([(URL(string: "https://swift.org/blog")!, "Swift Blog", day),
                      (URL(string: "https://swift.org/blog")!, "Swift Blog", day - 86_400),
                      (URL(string: "https://apple.com")!, "Apple", day - 90_000)])
        let visits = store.history()
        check("history lists every visit, not one row per url", visits.count == 3)
        check("history comes back newest first",
              visits.first?.title == "Swift Blog" && visits.map(\.at) == visits.map(\.at).sorted(by: >))
        check("history search matches a title", store.history(matching: "apple").count == 1)
        check("history search matches a url", store.history(matching: "swift.org").count == 2)
        check("history search is case-insensitive", store.history(matching: "SWIFT").count == 2)
        check("history search escapes LIKE wildcards", store.history(matching: "%").isEmpty)
        check("history search matching nothing comes back empty", store.history(matching: "zzzz").isEmpty)
        if let newest = store.history(matching: "swift.org").first {
            store.deleteVisit(newest.id)
            check("deleting one visit leaves that page's other visits alone",
                  store.history(matching: "swift.org").count == 1)
        } else {
            check("deleting one visit leaves that page's other visits alone", false)
        }

        // ⌥⌘⌫ on a command bar suggestion: the bar rolls a page's visits into one row, so
        // forgetting that row has to take every visit to it — and leave the other pages be.
        store.record([(URL(string: "https://swift.org/blog")!, "Swift Blog", day - 172_800)])
        store.forget(url: "https://swift.org/blog")
        check("forgetting a suggestion takes every visit to that page with it",
              store.history(matching: "swift.org").isEmpty)
        check("…and leaves the other pages alone", store.history(matching: "apple").count == 1)

        check("clearHistory empties visits", { store.clearHistory(); return store.recent().isEmpty }())
        try? FileManager.default.removeItem(at: dir)

        for (label, block) in [
            ("tab archive", Archive.check),
            ("content blocker", Blocker.check),
            ("browser import", ImportHooks.selfCheck),
            ("bookmark manager", BookmarkManager.check),
            ("icloud bookmark folders", Store.iCloudFolderCheck),
            ("icloud history twins", Store.iCloudVisitCheck),
            ("icloud sync bookkeeping", ICloudSyncChecks.check),
            ("url handling", URLHandling.check),
            ("site permissions", SitePermissions.check),
            ("developer mode", DeveloperMode.check),
            ("erase everything", EraseEverything.check),
            ("links that open another app", ExternalApps.check),
            ("extensions", ExtensionHost.check),
            ("profiles + spaces", ProfileManager.check),
            ("spaces", Spaces.check),
            ("search engines", Search.check),
            ("search suggestions", SearchSuggestions.check),
            ("instant links", InstantLinks.check),
            ("certificate trust", CertificateTrust.check),
            ("crash recovery", Crash.check),
            ("reader", Reader.check),
            ("act as chrome", ActAsChrome.check),
            ("command palette", Palette.check),
            ("clear browsing data", BrowsingData.check),
            ("tab suspension", Suspension.check),
            ("predictive loading", Predictive.check),
            ("keybindings", Keybindings.check),
            ("easels", EaselChecks.check),
            ("internal pages", VanePages.check),
            ("downloads", Downloads.check),
            ("on-device ai", AIHooks.check),
            ("cloud ai", CloudAI.check),
            ("tidy downloads", TidyDownloads.check),
            ("tab row glyph", TabRowGlyph.check),
            ("tidy tabs", TidyTabs.check),
            ("tidy titles", TidyTitles.check),
            ("per-site zoom", Zoom.check),
            ("export", Export.check),
            ("https-only", HTTPSOnly.check),
            ("bangs", Bangs.check),
            ("air traffic control", AirTraffic.check),
            ("self-update", UpdaterHooks.releaseCheck),
            ("quit question", QuitAsk.check),
            ("bundle replacement", UpdaterHooks.bundleReplacementCheck),
            ("page capture", { EaselHooks.captureChecks() }),
            ("drm probe", DRMCheck.check),
            ("pinned folders", Pins.check),
            ("local files", Files.check),
            ("saved passwords", Passwords.check),
            ("generated password redirects", GeneratedSubmission.check),
            ("passwords pane", { PasswordsHooks.paneCheck() }),
            ("window.open popups", Popup.check),
            ("app icon", AppIcon.check),
            ("live folders", GitHub.check),
            ("media tray", MediaTray.check),
            ("icloud journal", ICloudJournal.check),
            ("icloud library", ICloudLibraryAdapter.check),
            ("icloud extensions", ICloudPreferencesAdapter.check)
        ] {
            print(label)
            for (name, ok) in block() { check(name, ok) }
        }

        print("csv import")
        // Chrome's header, a password holding a comma and escaped quotes, and CRLF.
        let chrome = "name,url,username,password,note\r\n"
            + "GitHub,https://github.com/login,ada,\"pa,ss\"\"word\",\r\n"
        if let r = try? PasswordImport.parse(chrome) {
            check("chrome export parses", r.entries.count == 1)
            check("host is taken from the url", r.entries.first?.host == "github.com")
            check("comma and escaped quote survive", r.entries.first?.password == "pa,ss\"word")
        } else { check("chrome export parses", false) }

        // Safari's header capitalisation, a bare host, and a newline inside a password.
        let safari = "Title,URL,Username,Password,Notes\n"
            + "Bank,bank.example.com,ada@example.com,\"two\nlines\",\n"
            + "Empty,https://nope.example.com,ada,,\n"
        if let r = try? PasswordImport.parse(safari) {
            check("safari export parses", r.entries.count == 1)
            check("bare host without a scheme resolves", r.entries.first?.host == "bank.example.com")
            check("newline inside a quoted password survives", r.entries.first?.password == "two\nlines")
            check("row with no password is skipped, not imported blank", r.skipped == 1)
        } else { check("safari export parses", false) }

        // Firefox quotes every header cell; the field names still match.
        let firefox = "\"url\",\"username\",\"password\",\"httpRealm\"\n"
            + "\"https://mozilla.org\",\"ada\",\"hunter2\",\"\"\n"
        check("firefox export parses", (try? PasswordImport.parse(firefox))?.entries.count == 1)

        // Bitwarden joins a login's URIs into one cell with commas.
        let bitwarden = "folder,favorite,type,name,notes,fields,reprompt,login_uri,login_username,login_password,login_totp\n"
            + ",,login,Shop,,,0,\"https://shop.example/login,androidapp://com.shop,shop.example.org, https://shop.example/cart\",ada,pw,\n"
            + ",,login,App,,,0,androidapp://com.only,ada,pw,\n"
        if let r = try? PasswordImport.parse(bitwarden) {
            check("bitwarden: one entry per distinct web origin of a login",
                  r.entries.map(\.host) == ["shop.example", "shop.example.org"])
            check("bitwarden: a login with no web uri is skipped", r.skipped == 1)
        } else { check("bitwarden export parses", false) }
        check("a comma in a chrome url stays part of its query",
              (try? PasswordImport.parse("url,username,password\n\"https://a.example/?x=1,2\",ada,pw\n"))?.entries.map(\.host) == ["a.example"])

        var rejected = false
        do { _ = try PasswordImport.parse("a,b,c\n1,2,3\n") } catch { rejected = true }
        check("a file with no password column is rejected, not half-imported", rejected)

        let importFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-import-check-\(UUID().uuidString).csv")
        defer { try? FileManager.default.removeItem(at: importFile) }
        do {
            try ("url,username,password\n"
                + "https://saved.example,ada,first\n"
                + "https://blocked.example,ada,second\n")
                .write(to: importFile, atomically: true, encoding: .utf8)
            let result = try PasswordImport.importFile(importFile, save: { entry in
                entry.host != "blocked.example"
            })
            check("password import counts only credentials actually stored",
                  result.imported == 1 && result.failed == 1 && result.skipped == 0)
        } catch {
            check("password import counts only credentials actually stored", false)
        }

        for (name, ok) in LinkContextWebView.check() { check(name, ok) }

        finish("PASS (pure)")
    }
}
