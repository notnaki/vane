import XCTest
import SQLite3
@testable import vane
@testable import VanePasswords
@testable import VaneTools
@testable import VaneImport

@MainActor final class BrowserDataFidelityTests: XCTestCase {

    private func directory() throws -> URL {
        TestEnvironment.prepare()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vane-fidelity-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func destination() -> UUID {
        TestEnvironment.prepare()
        let id = UUID()
        _ = Store.store(for: id)
        addTeardownBlock { await MainActor.run { Store.forget(id) } }
        return id
    }

    private func sql(_ path: URL, _ sql: String) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func chromium(in dir: URL) throws -> BrowserProfile {
        try sql(dir.appendingPathComponent("History"), """
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, last_visit_time INTEGER, hidden INTEGER DEFAULT 0);
            CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
            INSERT INTO urls VALUES (1, 'https://example.invalid/a?x=1&y=2#fragment', '雪 "Title"', 13344473600000000, 0),
                (2, 'https://example.invalid/redirect-hop', '', 13344473600000000, 1);
            INSERT INTO visits VALUES (1, 1, 13344473600000000), (2, 1, 13344473599000000), (3, 2, 13344473600000000);
            """)
        try Data("""
            {"roots":{"bookmark_bar":{"type":"folder","children":[
                {"type":"url","url":"https://book.invalid/","name":"Bookmark"}]}}}
            """.utf8).write(to: dir.appendingPathComponent("Bookmarks"))
        return BrowserProfile(browser: "Chrome", profile: "Synthetic", path: dir,
                              hasHistory: true, hasBookmarks: true)
    }

    func testChromiumImportSkipsHiddenHistoryAndReadsAccountBookmarks() throws {
        let dir = try directory(), profile = try chromium(in: dir)
        try Data("""
            {"roots":{"bookmark_bar":{"type":"folder","children":[
                {"type":"url","url":"https://account.invalid/","name":"In the account"}]}}}
            """.utf8).write(to: dir.appendingPathComponent("AccountBookmarks"))
        let source = try BrowserImport.readSource(from: profile)
        XCTAssertEqual(source.visits.count, 2)
        XCTAssertFalse(source.visits.contains { $0.url.path == "/redirect-hop" })
        XCTAssertEqual(source.bookmarks.map(\.title), ["Bookmark", "In the account"])
    }

    func testChromiumImportLeavesOutTheHopsOfARedirect() throws {
        let dir = try directory(), profile = try chromium(in: dir)
        // As Chrome writes them: a link through a hop (CHAIN_START, then a server redirect with
        // CHAIN_END), and a page in a frame.
        try sql(dir.appendingPathComponent("History"), """
            DELETE FROM visits;
            ALTER TABLE visits ADD COLUMN transition INTEGER DEFAULT 0 NOT NULL;
            UPDATE urls SET hidden = 0;
            INSERT INTO visits VALUES (1, 2, 13344473600000000, 0x10000000), (2, 1, 13344473600000000, -1610612736),
                (3, 1, 13344473500000000, 0x30000001), (4, 1, 13344473400000000, 0x30000004);
            """)
        let source = try BrowserImport.readSource(from: profile)
        XCTAssertEqual(source.visits.map(\.url.path), ["/a", "/a"])
    }

    func testSecretExportIsOwnerOnlyEvenOverAReadableFile() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("vane-secret-\(UUID()).csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("old".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        try Export.write("url,username,password\n", to: file, secret: true)
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "url,username,password\n")
    }

    func testHTMLVariationsPreserveNestedPathUnicodeAndMultilineText() {
        let entries = Export.parseNetscapeEntries("""
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <dl><p><dt><h3>Work &#x1F680;</h3><dl><dt><h3>Caf&#233;</h3><dl>
            <dt> <a add_date = '1700000000' href = 'https://example.invalid/?a=1&amp;b=2'>雪
            &quot;Quoted&quot; &#39;title&#39;</a>
            </dl></dl></dl>
            """)
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.folder, "Work 🚀 / Café")
        XCTAssertEqual(entries.first?.row.url, "https://example.invalid/?a=1&b=2")
        XCTAssertEqual(entries.first?.row.title, "雪\n\"Quoted\" 'title'")
        XCTAssertEqual(entries.first?.importedAt?.timeIntervalSince1970, 1700000000)
    }

    func testHTMLFolderPathReturnsToParentAfterNestedFolderCloses() {
        let entries = Export.parseNetscapeEntries("""
            <DL><DT><H3>A</H3><DL><DT><H3>B</H3><DL>
            <DT><A HREF="https://one.invalid/">1</A>
            </DL><DT><A HREF="https://two.invalid/">2</A>
            </DL><DT><A HREF="https://three.invalid/">3</A></DL>
            """)
        XCTAssertEqual(entries.map(\.folder), ["A / B", "A", nil])
    }

    func testHTMLFolderPathStopsGrowingPastTheDepthLimit() throws {
        let depth = Export.maximumFolderDepth + 10
        let html = String(repeating: "<DT><H3>f</H3><DL>", count: depth)
            + "<DT><A HREF=\"https://deep.invalid/\">deep</A>" + String(repeating: "</DL>", count: depth)
        let entries = try Export.checkedNetscapeEntries(html)
        XCTAssertEqual(entries.first?.folder?.components(separatedBy: " / ").count, Export.maximumFolderDepth)
    }

    func testHTMLQuotedGreaterThanAndEntityDecodingAreSinglePass() {
        let rows = Export.parseNetscape("<DT><A HREF=\"https://example.invalid/?q=>&amp;literal=&amp;lt;\" ADD_DATE=\"12\">a &amp;lt; b</A>")
        XCTAssertEqual(rows.first?.url, "https://example.invalid/?q=>&literal=&lt;")
        XCTAssertEqual(rows.first?.title, "a &lt; b")
        XCTAssertEqual(rows.first?.at.timeIntervalSince1970, 12)
    }

    func testTruncatedBookmarkFileDoesNotImportItsValidPrefix() throws {
        let id = destination(), file = try directory().appendingPathComponent("bookmarks.html")
        try Data("<DL><DT><A HREF=\"https://keep.invalid\">Complete</A><DT><A HREF=\"https://truncated".utf8).write(to: file)
        XCTAssertThrowsError(try BookmarkImport.importFile(file, profileID: id))
        XCTAssertTrue(Store.store(for: id).bookmarks().isEmpty)
    }

    func testPasswordMalformedQuotesRejectBeforeAnySaveAndNeverEchoInput() throws {
        let dir = try directory(), file = dir.appendingPathComponent("passwords.csv")
        for malformed in ["url,username,password\nhttps://valid.invalid,a,valid\nhttps://bad.invalid,b,\"truncated",
                          "url,username,password\nhttps://bad.invalid,b,un\"quoted",
                          "url,username,password\nhttps://bad.invalid,b,\"closed\"junk"] {
            try Data(malformed.utf8).write(to: file)
            var saves = 0
            XCTAssertThrowsError(try PasswordImport.importFile(file) { _ in saves += 1; return true })
            XCTAssertEqual(saves, 0)
        }
        let secret = "SYNTHETIC-SECRET-HEADER"
        XCTAssertThrowsError(try PasswordImport.parse(secret + ",unknown\n")) { error in
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
    }

    func testInvalidPasswordFileDoesNotReadExistingCredentialMetadata() throws {
        let file = try directory().appendingPathComponent("missing.csv")
        var reads = 0
        func existing() -> Set<String> { reads += 1; return [] }
        XCTAssertThrowsError(try PasswordImport.importFile(file, existing: existing()) { _ in
            XCTFail("An unreadable file must not save credentials"); return false
        })
        XCTAssertEqual(reads, 0)
    }

    func testPasswordOverwideRowsRejectBeforeAnySave() throws {
        let file = try directory().appendingPathComponent("passwords.csv")
        try Export.write("url,username,password\nhttps://good.invalid,ada,valid\nhttps://bad.invalid,bob,part1,part2", to: file)
        var saves = 0
        XCTAssertThrowsError(try PasswordImport.importFile(file) { _ in saves += 1; return true })
        XCTAssertEqual(saves, 0)
    }

    func testHTMLAttributesInsideQuotedValuesCannotOverrideRealURL() {
        let rows = Export.parseNetscape(#"<DT><A TITLE='x HREF="https://wrong.invalid/"' HREF='https://right.invalid/'>T</A>"#)
        XCTAssertEqual(rows.first?.url, "https://right.invalid/")
    }

    func testPasswordBOMAliasesOriginAndQuotedFields() throws {
        let aliases = [("url", "username", "password"), ("Website URL", "User Name", "Password"),
                       ("login_uri", "login_username", "login_password"), ("Web Site", "Login", "Password"),
                       ("hostname", "email", "password")]
        for (u, a, p) in aliases {
            let csv = "\u{FEFF}" + Export.csv([[u, a, p], ["https://EXAMPLE.invalid:8443/login", " 雪,\"a\" ", "line1\r\nline2 🔑"],
                                             ["file:///tmp/no", "a", "ignored"], ["https://empty.invalid", "", ""]])
            let result = try PasswordImport.parse(csv)
            XCTAssertEqual(result.entries.count, 1)
            XCTAssertEqual(result.skipped, 2)
            XCTAssertEqual(result.entries.first?.origin, PasswordOrigin(host: "example.invalid", port: 8443))
            XCTAssertEqual(result.entries.first?.account, " 雪,\"a\" ")
            XCTAssertEqual(result.entries.first?.password, "line1\r\nline2 🔑")
        }
    }

    func testPasswordFileSavedByExcelWithSemicolons() throws {
        let csv = "\u{FEFF}Title;URL;Username;Password\r\nShop;https://a.invalid;jürgen;\"a;b\"\"c,d\"\r\n"
        let entry = try XCTUnwrap(PasswordImport.parse(csv).entries.first)
        XCTAssertEqual([entry.host, entry.account, entry.password], ["a.invalid", "jürgen", "a;b\"c,d"])
    }

    func testPasswordsUnderAnOldHTTPAddressAreSavedForTheHTTPSOne() throws {
        let file = try directory().appendingPathComponent("passwords.csv")
        try Export.write("url,username,password\nhttp://a.invalid/in,ada,old\nhttps://a.invalid,ada,new\nhttp://b.invalid,bob,1\nhttp://192.168.1.1,admin,2", to: file)
        var saved: [String] = []
        let result = try PasswordImport.importFile(file) { entry in
            saved.append(entry.origin.url.absoluteString + " " + entry.password); return true
        }
        XCTAssertEqual(saved, ["https://a.invalid new", "http://192.168.1.1 2", "https://b.invalid 1"])
        XCTAssertEqual(result.skipped, 1)
    }

    func testPasswordUsernameWinsOverAnEarlierEmailColumn() throws {
        let csv = Export.csv([["url", "email", "username", "password"], ["https://a.invalid", "ada@mail.invalid", "ada", "1"],
                              ["https://b.invalid", "bob@mail.invalid", "", "2"], ["https://c.invalid", "", "", "3"]])
        XCTAssertEqual(try PasswordImport.parse(csv).entries.map(\.account), ["ada", "bob@mail.invalid", ""])
    }

    func testPasswordRowsWithSeveralSitesAndALoginNameColumn() throws {
        let csv = Export.csv([["Account", "Login Name", "Password", "Web Site"],
                              ["Shop", "ada", "1", "https://a.invalid/in?x=1,2, https://b.invalid"]])
        let entries = try PasswordImport.parse(csv).entries
        XCTAssertEqual(entries.map(\.host), ["a.invalid", "b.invalid"])
        XCTAssertEqual(entries.map(\.account), ["ada", "ada"])
    }

    func testPasswordDuplicateRowsKeepFirstSuccessfulCredential() throws {
        let file = try directory().appendingPathComponent("passwords.csv")
        try Export.write(Export.csv([["url", "username", "password"],
            ["https://fixture.invalid/login", "ada", "first"],
            ["https://fixture.invalid/other", "ada", "older"],
            ["https://fixture.invalid:8443", "ada", "other-port"]]), to: file)
        var saved: [String: String] = [:]
        let result = try PasswordImport.importFile(file) { entry in
            saved[entry.origin.key(account: entry.account)] = entry.password; return true
        }
        XCTAssertEqual(saved[PasswordOrigin(host: "fixture.invalid").key(account: "ada")], "first")
        XCTAssertEqual(result.imported, 2)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.failed, 0)
    }

    func testDistinctChromiumMicrosecondVisitsDoNotCollapseDuringConversion() throws {
        let profile = try chromium(in: directory()), id = destination()
        try sql(profile.path.appendingPathComponent("History"), "DELETE FROM visits; INSERT INTO visits VALUES (1, 1, 13344473600000000), (2, 1, 13344473600000001)")
        let result = try BrowserImport.importAll(from: profile, profileID: id)
        XCTAssertEqual(result.history, 2)
        let dates = try Export.historyRows(profileID: id).map(\.at)
        XCTAssertEqual(dates.count, 2)
        if dates.count == 2 { XCTAssertGreaterThan(dates[0], dates[1]) }
        XCTAssertEqual(try BrowserImport.importAll(from: profile, profileID: id).history, 0)
    }

    func testNativeImportPreservesEveryVisitAndRepeatedImportAddsNothing() throws {
        let profile = try chromium(in: directory()), id = destination()
        let first = try BrowserImport.importAll(from: profile, profileID: id)
        XCTAssertEqual(first.history, 2)
        XCTAssertEqual(first.bookmarks, 1)
        let original = Store.store(for: id).history()
        XCTAssertEqual(original.map { $0.at.timeIntervalSince1970 }, [1700000000, 1699999999])
        let second = try BrowserImport.importAll(from: profile, profileID: id)
        XCTAssertEqual(second.history, 0)
        XCTAssertEqual(second.bookmarks, 0)
        XCTAssertEqual(Store.store(for: id).history(), original)
    }

    func testBookmarkStorageFailureRollsBackBrowserHistoryAndPreservesExistingData() throws {
        let profile = try chromium(in: directory()), id = destination(), store = Store.store(for: id)
        XCTAssertTrue(store.record(URL(string: "https://existing.invalid")!, title: "Keep"))
        let before = store.history()
        let path = ProfileManager.dbURL(for: id, in: Store.directory)
        try sql(path, "CREATE TRIGGER reject_bookmark BEFORE INSERT ON bookmarks BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END")
        XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: id))
        XCTAssertEqual(store.history(), before)
        XCTAssertTrue(store.bookmarks().isEmpty)
        try sql(path, "DROP TRIGGER reject_bookmark")
        XCTAssertEqual(try BrowserImport.importAll(from: profile, profileID: id).history, 2)
    }

    func testMalformedChromiumBookmarksRejectBeforeHistoryCommit() throws {
        let profile = try chromium(in: directory()), id = destination()
        try Data("{\"roots\": {".utf8).write(to: profile.path.appendingPathComponent("Bookmarks"))
        XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: id))
        XCTAssertTrue(Store.store(for: id).history().isEmpty)
    }

    func testLargeBookmarkRoundTripAndFirstURLWinsWithinProfile() throws {
        let id = destination(), other = destination(), file = try directory().appendingPathComponent("bookmarks.html")
        // Typed: left to inference, this one expression sits at the solver's limit on the CI
        // toolchain, and any `==` added elsewhere in the app stops the whole target building.
        let entries = (0..<2500).map { (index: Int) -> Export.BookmarkEntry in
            Export.BookmarkEntry(row: .init(url: "https://fixture.invalid/\(index)?q=雪&x=1#part", title: "Title \(index)\n雪 \"&\"", at: Date(timeIntervalSince1970: Double(1700000000 + index))), folder: index % 2 == 0 ? "Work / Café" : nil)
        }
        let normalizedURLs = entries.map { URL(string: $0.row.url)!.absoluteString }
        try Export.write(Export.bookmarksHTML(entries + [entries[0]]), to: file)
        XCTAssertEqual(try BookmarkImport.importFile(file, profileID: id).imported, 2500)
        let saved = try Export.bookmarkEntries(profileID: id)
        XCTAssertEqual(Set(saved.map(\.row.url)), Set(normalizedURLs))
        XCTAssertEqual(Set(saved.map(\.row.title)), Set(entries.map(\.row.title)))
        XCTAssertEqual(Set(saved.map(\.row.at)), Set(entries.map(\.row.at)))
        XCTAssertEqual(saved.filter { $0.folder == "Work / Café" }.count, 1250)
        XCTAssertEqual(try BookmarkImport.importFile(file, profileID: id).imported, 0)
        XCTAssertTrue(Store.store(for: other).bookmarks().isEmpty)
        try Export.write(Export.bookmarksHTML(saved), to: file)
        XCTAssertEqual(try BookmarkImport.importFile(file, profileID: other).imported, 2500)
        XCTAssertEqual(try Export.bookmarkEntries(profileID: other).map(\.row).sorted { $0.url < $1.url }, saved.map(\.row).sorted { $0.url < $1.url })
    }

    func testFirefoxAndSafariKeepAllVisitsWithMissingOptionalTitles() throws {
        let firefox = try directory(), safari = try directory()
        try sql(firefox.appendingPathComponent("places.sqlite"), """
            CREATE TABLE moz_places (id INTEGER PRIMARY KEY, url TEXT, title TEXT);
            CREATE TABLE moz_historyvisits (place_id INTEGER, visit_date INTEGER);
            CREATE TABLE moz_bookmarks (fk INTEGER, type INTEGER, title TEXT);
            INSERT INTO moz_places VALUES (1, 'https://firefox.invalid/', NULL);
            INSERT INTO moz_historyvisits VALUES (1, 1700000000000000), (1, 1699999999000000);
            INSERT INTO moz_bookmarks VALUES (1, 1, '雪 Bookmark'), (1, 2, 'Not a bookmark');
            """)
        try sql(safari.appendingPathComponent("History.db"), """
            CREATE TABLE history_items (id INTEGER PRIMARY KEY, url TEXT);
            CREATE TABLE history_visits (history_item INTEGER, title TEXT, visit_time REAL);
            INSERT INTO history_items VALUES (1, 'https://safari.invalid/');
            INSERT INTO history_visits VALUES (1, 'Newest', 721692800), (1, NULL, 721692799);
            """)
        let leaf: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://safari.invalid/",
                                   "URIDictionary": ["title": "雪 Bookmark"]]
        let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [leaf]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            .write(to: safari.appendingPathComponent("Bookmarks.plist"))
        for (name, dir) in [("Firefox", firefox), ("Safari", safari)] {
            let id = destination(), profile = BrowserProfile(browser: name, profile: "Synthetic", path: dir,
                                                             hasHistory: true, hasBookmarks: true)
            let result = try BrowserImport.importAll(from: profile, profileID: id)
            XCTAssertEqual(result.history, 2)
            XCTAssertEqual(result.bookmarks, 1)
            let rows = try Export.historyRows(profileID: id)
            XCTAssertEqual(rows.map { $0.at.timeIntervalSince1970 }, [1700000000, 1699999999])
            XCTAssertEqual(rows.last?.title, "")
            XCTAssertEqual(Export.parseHistoryCSV(Export.historyCSV(rows)), rows)
            XCTAssertEqual(try BrowserImport.importAll(from: profile, profileID: id).history, 0)
        }
    }

    func testSafariUnreadableHistoryDoesNotSilentlyImportBookmarks() throws {
        let dir = try directory(), id = destination()
        let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://safari.invalid/"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent("Bookmarks.plist"))
        let profile = BrowserProfile(browser: "Safari", profile: "Synthetic", path: dir, hasHistory: true, hasBookmarks: true)
        XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: id))
        XCTAssertTrue(Store.store(for: id).bookmarks().isEmpty)
    }

    func testLargeNativeHistoryRoundTripAndRepeatedImport() throws {
        let dir = try directory(), id = destination()
        try sql(dir.appendingPathComponent("History"), """
            CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT, last_visit_time INTEGER);
            CREATE TABLE visits (url INTEGER, visit_time INTEGER);
            WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<10000)
            INSERT INTO urls SELECT i, 'https://large.invalid/' || i, '雪 title ' || i, 13344473600000000 + i FROM n;
            INSERT INTO visits SELECT id, last_visit_time FROM urls;
            """)
        let profile = BrowserProfile(browser: "Chrome", profile: "Synthetic", path: dir, hasHistory: true, hasBookmarks: false)
        XCTAssertEqual(try BrowserImport.importAll(from: profile, profileID: id).history, 10000)
        let rows = try Export.historyRows(profileID: id)
        XCTAssertEqual(rows.count, 10000)
        XCTAssertEqual(Export.parseHistoryCSV(Export.historyCSV(rows)), rows)
        XCTAssertEqual(try BrowserImport.importAll(from: profile, profileID: id).history, 0)
        XCTAssertEqual(try Export.historyRows(profileID: id), rows)
    }

    func testHistoryExportsPreserveFractionalDatesAndQuotedFields() throws {
        let rows = [Export.Row(url: "https://fixture.invalid/path?a=1&b=2#frag", title: "雪, \"quote\"\nnext", at: Date(timeIntervalSince1970: 1700000000.125))]
        XCTAssertEqual(Export.parseHistoryCSV(Export.historyCSV(rows)), rows)
        let objects = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(Export.historyJSON(rows).utf8)) as? [[String: Any]])
        XCTAssertEqual(objects.first?["url"] as? String, rows[0].url)
        XCTAssertEqual(objects.first?["title"] as? String, rows[0].title)
        XCTAssertEqual(objects.first?["epoch"] as? Double, 1700000000.125)
    }

    func testStructurallyDamagedNativeBookmarksRejectValidPrefixAndHistory() throws {
        let chrome = try chromium(in: directory()), chromeID = destination()
        try Export.write("""
            {"roots":{"bookmark_bar":{"type":"folder","children":[
                {"type":"url","url":"https://valid.invalid/","name":"Keep"},
                {"type":"folder","children":"damaged"}]}}}
            """, to: chrome.path.appendingPathComponent("Bookmarks"))
        XCTAssertThrowsError(try BrowserImport.importAll(from: chrome, profileID: chromeID))
        XCTAssertTrue(Store.store(for: chromeID).history().isEmpty)
        XCTAssertTrue(Store.store(for: chromeID).bookmarks().isEmpty)

        let dir = try directory(), id = destination()
        try sql(dir.appendingPathComponent("History.db"), """
            CREATE TABLE history_items (id INTEGER, url TEXT);
            CREATE TABLE history_visits (history_item INTEGER, title TEXT, visit_time REAL);
            INSERT INTO history_items VALUES (1, 'https://valid.invalid/');
            INSERT INTO history_visits VALUES (1, 'Keep', 721692800);
            """)
        for plist in ["unrelated plist" as Any,
                      ["WebBookmarkType": "WebBookmarkTypeList", "Children": [
                        ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://valid.invalid/"],
                        ["WebBookmarkType": "WebBookmarkTypeLeaf"]]] as Any] {
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                .write(to: dir.appendingPathComponent("Bookmarks.plist"))
            let profile = BrowserProfile(browser: "Safari", profile: "Synthetic", path: dir, hasHistory: true, hasBookmarks: true)
            XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: id))
            XCTAssertTrue(Store.store(for: id).history().isEmpty)
            XCTAssertTrue(Store.store(for: id).bookmarks().isEmpty)
        }
    }

    func testUnicodeAttributeNamesCannotHideURLOrDateAttributes() throws {
        let id = destination(), file = try directory().appendingPathComponent("bookmarks.html")
        try Export.write(#"<DL><DT><A DATA-雪='x HREF="https://wrong.invalid/" ADD_DATE="42"' HREF='https://right.invalid/' ADD_DATE='1700000000'>T</A></DL>"#, to: file)
        XCTAssertEqual(try BookmarkImport.importFile(file, profileID: id).imported, 1)
        let saved = try Export.bookmarkEntries(profileID: id)
        XCTAssertEqual(saved.first?.row.url, "https://right.invalid/")
        XCTAssertEqual(saved.first?.row.at.timeIntervalSince1970, 1700000000)
    }

    func testMalformedNativeTitlesRejectBothCategoriesRatherThanLosingText() throws {
        let chrome = try chromium(in: directory()), id = destination()
        for title in [42 as Any, NSNull() as Any] {
            let json: [String: Any] = ["roots": ["bookmark_bar": ["type": "folder", "children": [
                ["type": "url", "url": "https://prefix.invalid/", "name": "Keep"],
                ["type": "url", "url": "https://damaged.invalid/", "name": title]]]]]
            try JSONSerialization.data(withJSONObject: json).write(to: chrome.path.appendingPathComponent("Bookmarks"))
            XCTAssertThrowsError(try BrowserImport.importAll(from: chrome, profileID: id))
            XCTAssertTrue(Store.store(for: id).history().isEmpty)
            XCTAssertTrue(Store.store(for: id).bookmarks().isEmpty)
        }
        let dir = try directory(), safariID = destination()
        try sql(dir.appendingPathComponent("History.db"), """
            CREATE TABLE history_items (id INTEGER, url TEXT);
            CREATE TABLE history_visits (history_item INTEGER, title TEXT, visit_time REAL);
            INSERT INTO history_items VALUES (1, 'https://prefix.invalid/');
            INSERT INTO history_visits VALUES (1, 'Keep', 721692800);
            """)
        for dictionary in [["title": 42] as Any, "damaged dictionary" as Any] {
            let plist: [String: Any] = ["WebBookmarkType": "WebBookmarkTypeList", "Children": [
                ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://prefix.invalid/", "URIDictionary": ["title": "Keep"]],
                ["WebBookmarkType": "WebBookmarkTypeLeaf", "URLString": "https://damaged.invalid/", "URIDictionary": dictionary]]]
            try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                .write(to: dir.appendingPathComponent("Bookmarks.plist"))
            let profile = BrowserProfile(browser: "Safari", profile: "Synthetic", path: dir, hasHistory: true, hasBookmarks: true)
            XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: safariID))
            XCTAssertTrue(Store.store(for: safariID).history().isEmpty)
            XCTAssertTrue(Store.store(for: safariID).bookmarks().isEmpty)
        }
    }

    func testUnrepresentableBookmarkDateUsesMissingDateNormalization() {
        for date in ["1e300", "-1e300", "nan", "inf", "not-a-date"] {
            let parsed = Export.parseNetscapeEntries("<DL><DT><A HREF='https://fixture.invalid/' ADD_DATE='\(date)'>Title</A></DL>")
            XCTAssertEqual(parsed.count, 1)
            XCTAssertNil(parsed.first?.importedAt)
        }
    }

    func testCorruptStoredDatesFailExportBeforeReplacingOutput() throws {
        let id = destination(), dir = try directory(), output = dir.appendingPathComponent("existing.html")
        try Export.write("existing output", to: output)
        try sql(ProfileManager.dbURL(for: id, in: Store.directory), "INSERT INTO bookmarks (url, title, at) VALUES ('https://fixture.invalid/', 'Title', 1e300)")
        XCTAssertThrowsError(try Export.bookmarkEntries(profileID: id))
        try sql(ProfileManager.dbURL(for: id, in: Store.directory), "INSERT INTO visits (url, title, at) VALUES ('https://fixture.invalid/', 'Title', 1e300)")
        XCTAssertThrowsError(try Export.text(for: .historyJSON, profileID: id))
        XCTAssertEqual(try String(contentsOf: output, encoding: .utf8), "existing output")
    }

    func testBookmarkImportCountsUnsupportedURLsAndRejectsHostlessWebURLs() throws {
        let file = try directory().appendingPathComponent("bookmarks.html"), id = destination()
        try Export.write("""
            <DL><DT><A HREF="HTTPS://fixture.invalid/UPPER">Keep</A>
            <DT><A HREF="https:///">No host</A><DT><A HREF="about:blank">Not web</A></DL>
            """, to: file)
        let result = try BookmarkImport.importFile(file, profileID: id)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(Store.store(for: id).bookmarks().map(\.title), ["Keep"])
    }

    func testPasswordExistingEntriesAndFailedDuplicateRetryHaveAccurateCounts() throws {
        let file = try directory().appendingPathComponent("passwords.csv")
        try Export.write(Export.csv([["url", "username", "password"],
            ["https://existing.invalid", "ada", "replacement"],
            ["https://retry.invalid", "ada", "failed"],
            ["https://retry.invalid", "ada", "succeeds"]]), to: file)
        var passwords: [String] = []
        let result = try PasswordImport.importFile(file,
            existing: [PasswordOrigin(host: "existing.invalid").key(account: "ada")]) { entry in
                passwords.append(entry.password); return entry.password == "succeeds"
            }
        XCTAssertEqual(passwords, ["failed", "succeeds"])
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.failed, 1)
    }

    func testBookmarkImportCommitFailureRollsBackFoldersAndRows() throws {
        let dir = try directory(), path = dir.appendingPathComponent("db.sqlite"), store = Store(path: path.path)
        var reader: OpaquePointer?
        XCTAssertEqual(sqlite3_open(path.path, &reader), SQLITE_OK)
        defer { sqlite3_close(reader) }
        let writer = try StoreSQLiteFixture.writer(store)
        XCTAssertEqual(sqlite3_exec(writer, "PRAGMA journal_mode=DELETE", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(reader, "BEGIN; SELECT * FROM bookmarks", nil, nil, nil), SQLITE_OK)
        let items = [BookmarkImportItem(url: URL(string: "https://fixture.invalid/")!, title: "Keep", folder: "Folder")]
        XCTAssertNil(store.importBookmarks(items))
        XCTAssertEqual(sqlite3_exec(reader, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        XCTAssertTrue(store.bookmarks().isEmpty)
        XCTAssertTrue(store.bookmarkFolders().isEmpty)
        XCTAssertEqual(store.importBookmarks(items)?.imported, 1)
    }

    func testNativeCorruptHistoryRejectsBothCategoriesAndPreservesExistingOutput() throws {
        let profile = try chromium(in: directory()), id = destination()
        try Data("not a SQLite database".utf8).write(to: profile.path.appendingPathComponent("History"))
        XCTAssertThrowsError(try BrowserImport.importAll(from: profile, profileID: id))
        XCTAssertTrue(Store.store(for: id).bookmarks().isEmpty)
        XCTAssertTrue(Store.store(for: id).history().isEmpty)
    }

    func testUnreadableSourcesAndFailedExportsPreserveExistingOutput() throws {
        let id = destination(), dir = try directory(), file = dir.appendingPathComponent("existing.html")
        try Data("existing output".utf8).write(to: file)
        XCTAssertThrowsError(try BookmarkImport.importFile(dir, profileID: id))
        XCTAssertThrowsError(try PasswordImport.importFile(dir))
        try sql(ProfileManager.dbURL(for: id, in: Store.directory), "DROP TABLE bookmarks")
        XCTAssertThrowsError(try Export.write(Export.text(for: .bookmarks, profileID: id), to: file))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "existing output")
        XCTAssertThrowsError(try Export.write("new output", to: dir.appendingPathComponent("absent/out.html")))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "existing output")
    }
}
