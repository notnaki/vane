import AppKit
import Security
import SQLite3
import UniformTypeIdentifiers
import vane
import VanePasswords

/// The half of `Export` that reads a profile, writes files and asks the user (menu items
/// only). The formats every importer shares (Netscape HTML, escaping) stay in vane's
/// Export.swift, which bookmarks, error pages and VaneImport use.
extension Export {

    // MARK: Reading a profile

    /// Read-only second connection to the active profile's db. Store keeps its own handle
    /// open in WAL mode; one checked read transaction gives a complete export snapshot.
    private static func message(_ operation: String, db: OpaquePointer?, code: Int32) -> Failure {
        let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite error \(code)"
        return Failure("Could not \(operation) the browsing database: \(detail)")
    }

    /// A complete read snapshot. Returning only after SQLITE_DONE is the important part:
    /// SQLite may yield rows and then fail, and those rows are not a successful export.
    private static func snapshot<T>(_ sql: String, path: String,
                                    row: (OpaquePointer) throws -> T) throws -> [T] {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let opened = sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil)
        guard opened == SQLITE_OK, let db else { throw message("open", db: db, code: opened) }
        let began = sqlite3_exec(db, "BEGIN", nil, nil, nil)
        guard began == SQLITE_OK else { throw message("begin reading", db: db, code: began) }
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        let prepared = sqlite3_prepare_v2(db, sql, -1, &st, nil)
        guard prepared == SQLITE_OK, let statement = st else {
            throw message("prepare the export", db: db, code: prepared)
        }
        var out: [T] = []
        var stepped = sqlite3_step(statement)
        while stepped == SQLITE_ROW {
            out.append(try row(statement))
            stepped = sqlite3_step(statement)
        }
        guard stepped == SQLITE_DONE else { throw message("read", db: db, code: stepped) }
        sqlite3_finalize(statement)
        st = nil
        let ended = sqlite3_exec(db, "COMMIT", nil, nil, nil)
        guard ended == SQLITE_OK else { throw message("finish reading", db: db, code: ended) }
        committed = true
        return out
    }


    private static func storedDate(_ epoch: Double) throws -> Date {
        guard usableEpoch(epoch) else { throw Failure("The browsing database contains an unsupported timestamp. No file was exported.") }
        return Date(timeIntervalSince1970: epoch)
    }

    private static func rows(_ sql: String, path: String) throws -> [Row] {
        try snapshot(sql, path: path) { st in
            func text(_ c: Int32) -> String {
                sqlite3_column_text(st, c).map { String(cString: $0) } ?? ""
            }
            return Row(url: text(0), title: text(1),
                       at: try storedDate(sqlite3_column_double(st, 2)))
        }
    }

    private static func rows(_ sql: String, profileID: UUID) throws -> [Row] {
        try rows(sql, path: ProfileManager.dbURL(for: profileID, in: Store.directory).path)
    }

    static func bookmarkEntries(profileID: UUID = ProfileManager.activeProfileID) throws -> [BookmarkEntry] {
        let path = ProfileManager.dbURL(for: profileID, in: Store.directory).path
        let sql = """
            SELECT b.url, b.title, b.at, f.name FROM bookmarks b
            LEFT JOIN bookmark_folders f ON f.id = b.folder_id
            ORDER BY f.position, b.at DESC
            """
        return try snapshot(sql, path: path) { st in
            func text(_ col: Int32) -> String {
                sqlite3_column_text(st, col).map { String(cString: $0) } ?? ""
            }
            let folder = sqlite3_column_type(st, 3) == SQLITE_NULL ? nil : text(3)
            let at = try storedDate(sqlite3_column_double(st, 2))
            return BookmarkEntry(row: Row(url: text(0), title: text(1), at: at),
                                 folder: folder, importedAt: at)
        }
    }

    /// One row per *visit*, not per url: that is what the table holds, and collapsing it
    /// would throw away the visit history the user asked to export.
    /// ponytail: the whole table, built into one String in memory. A heavy profile is a few
    /// hundred thousand rows — tens of MB, written once, on a user-initiated action. The
    /// ceiling is a machine where that matters; the fix then is streaming to a FileHandle,
    /// not a date range nobody asked for.
    static func historyRows(profileID: UUID = ProfileManager.activeProfileID) throws -> [Row] {
        try rows("SELECT url, title, at FROM visits ORDER BY at DESC", profileID: profileID)
    }


    // MARK: CSV

    /// RFC 4180, the writing half of `CSV.rows`. A field is quoted when it holds a comma, a
    /// quote, a newline or edge whitespace; embedded quotes double. Anything less than this
    /// corrupts precisely the passwords you would least like corrupted.
    static func field(_ value: String) -> String {
        let needsQuotes = value.unicodeScalars.contains(where: { $0 == "," || $0 == "\"" || Character($0).isNewline })
            || value.hasPrefix(" ") || value.hasSuffix(" ")
        guard needsQuotes else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"", options: .literal) + "\""
    }

    /// CRLF because RFC 4180 says so and Excel cares; `CSV.rows` reads it as one line break.
    static func csv(_ rows: [[String]]) -> String {
        rows.map { $0.map(field).joined(separator: ",") }.joined(separator: "\r\n") + "\r\n"
    }

    // MARK: History

    private static var iso: ISO8601DateFormatter {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }

    /// Spreadsheet importers can evaluate syntax-quoted text. History is untrusted:
    /// prefix risky cells with an apostrophe; JSON remains the exact-value export.
    private static func historyText(_ value: String) -> String {
        let significant = value.drop(while: { $0.isWhitespace })
        let formula = significant.first.map { "=+-@".contains($0) } ?? false
        let control = value.prefix(while: { $0.isWhitespace }).contains { $0 == "\t" || $0 == "\r" || $0 == "\n" || $0 == "\r\n" }
        return formula || control ? "'" + value : value
    }

    /// Two date columns on purpose: `visited_at` is for the human reading the file, `epoch`
    /// is the one that survives a round trip — Swift prints a Double in its shortest
    /// round-trippable form, so `Double(epoch)!` is bit-for-bit the date that went in, which
    /// ISO-8601 (whole seconds) is not.
    static func historyCSVRows(_ rows: [Row]) -> [[String]] {
        let formatter = iso
        return [["url", "title", "visited_at", "epoch"]] + rows.map {
            [historyText($0.url), historyText($0.title), formatter.string(from: $0.at), String($0.at.timeIntervalSince1970)]
        }
    }

    static func historyCSV(_ rows: [Row]) -> String { csv(historyCSVRows(rows)) }

    /// Read history CSV with the existing RFC 4180 reader. Formula-neutralizing
    /// apostrophes are retained; JSON preserves exact original text.
    static func parseHistoryCSV(_ text: String) -> [Row] {
        CSV.rows(text).dropFirst().compactMap { row in
            guard row.count >= 4, let epoch = Double(row[3]) else { return nil }
            return Row(url: row[0], title: row[1], at: Date(timeIntervalSince1970: epoch))
        }
    }

    /// ponytail: JSONSerialization, not Codable — the shape is three keys and writing an
    /// Encodable struct to get the same bytes is more code, not less.
    static func historyJSON(_ rows: [Row]) -> String {
        let formatter = iso
        let objects = rows.map {
            ["url": $0.url, "title": $0.title,
             "visited_at": formatter.string(from: $0.at), "epoch": $0.at.timeIntervalSince1970] as [String: Any]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: objects,
                                                     options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text + "\n"
    }

    // MARK: Passwords

    /// 'Vane' as an OSType, and the per-profile security domain rule.
    /// ponytail: both are duplicated from Passwords.swift, which keeps them private. That is
    /// a real hazard — change the creator code there and this exports nothing — but the
    /// alternative is widening that file's API, and the constant is fixed forever by the
    /// items already sitting in users' keychains. Move both here → there when you next touch
    /// Passwords.swift.

    /// Every credential *Vane* saved for one profile. The creator code is what keeps this
    /// from sweeping up Safari's, `gh`'s or a password manager's items for the same host;
    /// the default profile carries no security domain, so its enumeration additionally drops
    /// anything stamped with another profile's domain — same rule as `Passwords.deleteAll`.
    ///
    /// Returns `PasswordImport.Entry` so the round-trip check compares like with like.
    static func savedPasswords(profileID: UUID = ProfileManager.activeProfileID) throws -> [PasswordImport.Entry] {
        try Passwords.exportEntries(profileID: profileID)
    }

    /// Chrome's column names, because that is the header `PasswordImport` matches on and the
    /// one every other password manager also accepts. The url is written with a scheme —
    /// `PasswordImport` copes with a bare host, but 1Password and Bitwarden want the scheme.
    /// A username or password a spreadsheet would read as a formula gets a leading
    /// apostrophe; `PasswordImport` takes it off again.
    static func passwordsCSV(_ entries: [PasswordImport.Entry]) -> String {
        csv([["name", "url", "username", "password", "note"]] + entries.map {
            [PasswordImport.quoted($0.host), $0.origin.url.absoluteString,
             PasswordImport.quoted($0.account), PasswordImport.quoted($0.password), ""]
        })
    }

    // MARK: Writing

    static func text(for kind: Kind, profileID: UUID = ProfileManager.activeProfileID) throws -> String {
        switch kind {
        case .bookmarks:   bookmarksHTML(try bookmarkEntries(profileID: profileID))
        case .historyJSON: historyJSON(try historyRows(profileID: profileID))
        case .historyCSV:  historyCSV(try historyRows(profileID: profileID))
        case .passwords:   passwordsCSV(try savedPasswords(profileID: profileID))
        }
    }

    /// UTF-8 with no BOM: `Data(string.utf8)` never writes one, where
    /// `String.write(to:atomically:encoding:)` is free to. Chrome's bookmark importer chokes
    /// on a BOM before the doctype, so this is not academic.
    static func write(_ text: String, to url: URL, secret: Bool = false) throws {
        // A plaintext credential file has no business being group- or world-readable, not
        // even for the moment between writing it and changing its mode.
        if secret { return try BackupIO.writeSelected(Data(text.utf8), url) }
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    // MARK: UI

    private static func defaultName(_ kind: Kind, on day: Date = .now) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")   // never yyyy-MM-dd in a Buddhist calendar
        f.dateFormat = "yyyy-MM-dd"
        let stamp = f.string(from: day)
        switch kind {
        case .bookmarks:   return "vane-bookmarks-\(stamp).html"
        case .historyJSON: return "vane-history-\(stamp).json"
        case .historyCSV:  return "vane-history-\(stamp).csv"
        case .passwords:   return "vane-passwords-PLAINTEXT-\(stamp).csv"
        }
    }

    @MainActor private static func contentType(_ kind: Kind) -> UTType {
        switch kind {
        case .bookmarks:   .html
        case .historyJSON: .json
        case .historyCSV, .passwords: .commaSeparatedText
        }
    }

    /// The password export writes every credential in the clear. One button is not enough
    /// friction for that, so the word has to be typed: no muscle-memory Return, no
    /// mis-click, and the alert says the dangerous thing out loud instead of hinting at it.
    @MainActor private static func confirmPlaintext() -> Bool {
        let alert = StyledAlert()
        alert.alertStyle = .critical
        alert.messageText = "Export every saved password in plain text?"
        alert.informativeText = "The file Vane writes contains your passwords as readable "
            + "text. Anyone who opens it — or any app, backup or sync service that reads the "
            + "folder you save it in — can read all of them.\n\n"
            + "Type EXPORT below if that is what you want."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "EXPORT"
        alert.accessoryView = field
        // Cancel first, so it is the default button and Return does nothing dangerous.
        alert.addButton(withTitle: "Cancel")
        let export = alert.addButton(withTitle: "Export Passwords")
        export.hasDestructiveAction = true
        export.isEnabled = false
        func typed() -> Bool { field.stringValue.trimmingCharacters(in: .whitespaces).uppercased() == "EXPORT" }
        // Never a press that closes the card and exports nothing.
        let watcher = EraseEverything.Watcher { export.isEnabled = typed() }
        field.delegate = watcher
        alert.window.initialFirstResponder = field
        return withExtendedLifetime(watcher) { alert.runModal() == .alertSecondButtonReturn && typed() }
    }

    @MainActor static func chooseAndExport(_ kind: Kind,
                                profileID: UUID = ProfileManager.activeProfileID,
                                authenticate: @MainActor (String, @escaping @MainActor (Bool) -> Void) -> Void
                                    = { Passwords.authenticate($0, $1) }) {
        // Every password in the clear asks the Mac who you are first, like revealing one does.
        guard kind == .passwords else { return save(kind, profileID: profileID) }
        authenticate("export your saved passwords") { ok in
            guard ok, confirmPlaintext() else { return }
            save(kind, profileID: profileID)
        }
    }

    @MainActor private static func save(_ kind: Kind, profileID: UUID) {
        let panel = NSSavePanel()
        panel.title = "Export"
        panel.nameFieldStringValue = defaultName(kind)
        panel.allowedContentTypes = [contentType(kind)]
        let profileName = ProfileManager.shared.profiles.first(where: { $0.id == profileID })?.name
            ?? "Unavailable Profile"
        panel.message = kind == .passwords
            ? "This file will contain your passwords in plain text. Delete it when you are done."
            : "Exporting from the profile “\(profileName)”."
        guard panel.runModal() == .OK, let file = panel.url else { return }

        Task {
            let alert = StyledAlert()
            alert.symbol = "square.and.arrow.up"
            do {
                let count = try await exportFile(kind, profileID: profileID, to: file)
                alert.messageText = "Exported \(countDescription(kind, count)) to \(file.lastPathComponent)."
                alert.informativeText = kind == .passwords
                    ? "That file is plain text. Delete it as soon as you have imported it elsewhere."
                    : (kind == .bookmarks ? "Chrome, Safari, Firefox and Edge can all import this file." : "")
            } catch {
                alert.symbol = "exclamationmark.triangle"
                alert.messageText = "Could not export that data."
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }

    /// Count comes from the very same snapshot that is formatted and written. Re-parsing
    /// a many-megabyte export just to display its count doubles the expensive work.
    static func exportFile(_ kind: Kind, profileID: UUID, to file: URL) async throws -> Int {
        try await ImportWork.run {
            let body: String, count: Int
            switch kind {
            case .bookmarks:
                let entries = try bookmarkEntries(profileID: profileID)
                body = bookmarksHTML(entries); count = entries.count
            case .historyJSON, .historyCSV:
                let entries = try historyRows(profileID: profileID)
                body = kind == .historyJSON ? historyJSON(entries) : historyCSV(entries)
                count = entries.count
            case .passwords:
                let entries = try savedPasswords(profileID: profileID)
                body = passwordsCSV(entries); count = entries.count
            }
            try Task.checkCancellation()
            try write(body, to: file, secret: kind == .passwords)
            return count
        }
    }

    private static func countDescription(_ kind: Kind, _ count: Int) -> String {
        switch kind {
        case .bookmarks: return "\(count) bookmark\(count == 1 ? "" : "s")"
        case .historyJSON, .historyCSV: return "\(count) history entr\(count == 1 ? "y" : "ies")"
        case .passwords: return "\(count) password\(count == 1 ? "" : "s")"
        }
    }

    // MARK: Offline checks

    /// Pure-logic assertions: escaping, the Netscape structure, RFC 4180 quoting, and the
    /// round trips that are the whole point — a Vane export has to read back through Vane's
    /// own importers. No keychain, no sqlite, no window server; the file-writing half is
    /// covered by writing real files into a temp directory below.
    package static func check() -> [(String, Bool)] {
        var out: [(String, Bool)] = []
        func assert(_ name: String, _ ok: Bool) { out.append((name, ok)) }

        // MARK: escaping

        let nasty = Row(url: "https://example.com/?a=1&b=2&c=\"x\"",
                        title: "Tom & Jerry <script>alert(\"hi\")</script>",
                        at: Date(timeIntervalSince1970: 1_700_000_000))
        let unicode = Row(url: "https://example.com/café",
                          title: "Café — 日本語 — ünïcøde 🎧",
                          at: Date(timeIntervalSince1970: 1_600_000_000))
        let plain = Row(url: "https://apple.com", title: "Apple",
                        at: Date(timeIntervalSince1970: 1_500_000_000))
        let html = bookmarksHTML([nasty, unicode, plain])

        assert("bookmark html: a title's < and > are escaped, not written raw",
               !html.contains("<script>") && html.contains("&lt;script&gt;"))
        assert("bookmark html: a bare & in a title becomes &amp;",
               html.contains("Tom &amp; Jerry"))
        assert("bookmark html: a quote in a title cannot close the attribute",
               html.contains("&quot;hi&quot;"))
        assert("bookmark html: & inside a url is escaped too",
               html.contains("?a=1&amp;b=2") && !html.contains("?a=1&b=2"))
        assert("bookmark html: escaping is not applied twice",
               !html.contains("&amp;amp;") && !html.contains("&amp;lt;"))
        assert("bookmark html: non-ascii titles are written as themselves, not entities",
               html.contains("Café — 日本語 — ünïcøde 🎧"))

        // MARK: netscape structure — what other browsers' importers key off

        let lines = html.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        assert("netscape: the doctype is the first line, byte for byte",
               lines.first == "<!DOCTYPE NETSCAPE-Bookmark-file-1>")
        assert("netscape: the charset meta is present and says UTF-8",
               html.contains("<META HTTP-EQUIV=\"Content-Type\" CONTENT=\"text/html; charset=UTF-8\">"))
        assert("netscape: there is an <H1> heading before the list",
               html.range(of: "<H1>")! .lowerBound < html.range(of: "<DL><p>")!.lowerBound)
        assert("netscape: the list opens with <DL><p> and closes with </DL><p>",
               html.contains("<DL><p>") && html.hasSuffix("</DL><p>\n"))
        assert("netscape: one <DT><A HREF= entry per bookmark",
               html.components(separatedBy: "<DT><A HREF=").count - 1 == 3)
        assert("netscape: ADD_DATE is whole epoch seconds, not a float or a date string",
               html.contains("ADD_DATE=\"1700000000\"") && !html.contains("ADD_DATE=\"1700000000.0"))
        assert("netscape: the file is valid UTF-8 with no BOM",
               !Data(html.utf8).starts(with: [0xEF, 0xBB, 0xBF]) && !html.hasPrefix("\u{FEFF}"))

        // MARK: bookmark round trip

        let back = parseNetscape(html)
        assert("bookmark round trip: every entry comes back", back.count == 3)
        assert("bookmark round trip: urls survive escaping unchanged",
               back.map(\.url) == [nasty.url, unicode.url, plain.url])
        assert("bookmark round trip: titles survive escaping unchanged",
               back.map(\.title) == [nasty.title, unicode.title, plain.title])
        assert("bookmark round trip: ADD_DATE comes back as the same second",
               back.map { Int($0.at.timeIntervalSince1970) } == [1_700_000_000, 1_600_000_000, 1_500_000_000])
        // The reader is written against the format, not against our writer: Chrome's own
        // export puts extra attributes on the anchor and indents differently.
        let chrome = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>
            <DT><H3 ADD_DATE="1601301295" PERSONAL_TOOLBAR_FOLDER="true">Bookmarks bar</H3>
            <DL><p>
                <DT><A HREF="https://news.ycombinator.com/" ADD_DATE="1601301300" ICON="data:image/png;base64,AA">Hacker &amp; News</A>
            </DL><p>
        </DL><p>
        """
        let fromChrome = parseNetscape(chrome)
        assert("bookmark reader: a real Chrome export parses (folders, ICON, nesting)",
               fromChrome.count == 1 && fromChrome[0].url == "https://news.ycombinator.com/"
                   && fromChrome[0].title == "Hacker & News")

        // MARK: csv quoting

        assert("csv: a plain value is not quoted", field("hello") == "hello")
        assert("csv: a value with a comma is quoted", field("a,b") == "\"a,b\"")
        assert("csv: a quote is doubled inside quotes", field("say \"hi\"") == "\"say \"\"hi\"\"\"")
        assert("csv: a newline forces quoting", field("two\nlines") == "\"two\nlines\"")
        assert("csv: edge whitespace is preserved by quoting", field(" pad ") == "\" pad \"")
        assert("csv: rows are CRLF terminated", csv([["a"], ["b"]]) == "a\r\nb\r\n")

        // MARK: history round trip — export, then read back with the existing reader

        let historyIn = [
            Row(url: "https://example.com/a?x=1,2", title: "Comma, in the title",
                at: Date(timeIntervalSince1970: 1_700_000_000.5)),
            Row(url: "https://example.com/b", title: "He said \"hello\"",
                at: Date(timeIntervalSince1970: 1_699_999_999.25)),
            Row(url: "https://example.com/c", title: "two\nlines",
                at: Date(timeIntervalSince1970: 1_690_000_000)),
            Row(url: "https://example.com/d", title: "",
                at: Date(timeIntervalSince1970: 1_680_000_000)),
            Row(url: "https://example.com/e", title: "Café 日本語 🎧",
                at: Date(timeIntervalSince1970: 1_670_000_000)),
        ]
        let historyText = historyCSV(historyIn)
        let parsed = CSV.rows(historyText)
        assert("history csv: the header is the four documented columns",
               parsed.first == ["url", "title", "visited_at", "epoch"])
        assert("history csv: the existing RFC 4180 reader sees every row",
               parsed.count == historyIn.count + 1)
        assert("history csv: a row with an empty title is not dropped as blank",
               parsed.contains { $0.first == "https://example.com/d" })
        let historyOut = parseHistoryCSV(historyText)
        assert("history csv round trip: same number of rows", historyOut.count == historyIn.count)
        assert("history csv round trip: identical rows, dates included", historyOut == historyIn)
        assert("history csv round trip: the ISO column agrees with the epoch column",
               parsed.dropFirst().allSatisfy {
                   iso.date(from: $0[2])?.timeIntervalSince1970 == (Double($0[3]) ?? -1).rounded(.down)
               })

        let json = (try? JSONSerialization.jsonObject(with: Data(historyJSON(historyIn).utf8))) as? [[String: Any]]
        assert("history json: parses as an array of objects, one per visit",
               json?.count == historyIn.count)
        assert("history json: a title with a quote and a newline survives",
               json?[1]["title"] as? String == "He said \"hello\"" && json?[2]["title"] as? String == "two\nlines")
        assert("history json: the epoch is a number, not a string",
               json?.first?["epoch"] as? Double == 1_700_000_000.5)

        // MARK: password round trip — through the importer that will actually read it

        let credentials = [
            PasswordImport.Entry(host: "github.com", account: "ada", password: "pa,ss\"word"),
            PasswordImport.Entry(host: "bank.example.com", account: "ada@example.com", password: "two\nlines"),
            PasswordImport.Entry(host: "unicode.example", account: "ünïcøde", password: "hünter2 🎧"),
        ]
        let pwText = passwordsCSV(credentials)
        if let round = try? PasswordImport.parse(pwText) {
            assert("password csv round trip: every credential comes back", round.entries.count == 3)
            assert("password csv round trip: nothing was skipped", round.skipped == 0)
            assert("password csv round trip: hosts match",
                   round.entries.map(\.host) == credentials.map(\.host))
            assert("password csv round trip: accounts match",
                   round.entries.map(\.account) == credentials.map(\.account))
            assert("password csv round trip: commas, quotes, newlines and unicode survive",
                   round.entries.map(\.password) == credentials.map(\.password))
        } else {
            assert("password csv round trip: PasswordImport accepts our own export", false)
        }
        assert("password csv: the header is the one PasswordImport matches on",
               pwText.hasPrefix("name,url,username,password,note\r\n"))
        assert("password csv: urls carry a scheme for 1Password and Bitwarden",
               pwText.contains("https://github.com"))

        // MARK: empty collections

        let emptyHTML = bookmarksHTML([Row]())
        assert("empty bookmarks: still a valid, importable Netscape file",
               emptyHTML.hasPrefix("<!DOCTYPE NETSCAPE-Bookmark-file-1>") && emptyHTML.hasSuffix("</DL><p>\n"))
        assert("empty bookmarks: parses back to nothing, no crash", parseNetscape(emptyHTML).isEmpty)
        assert("empty history csv: header only, and it round-trips to nothing",
               CSV.rows(historyCSV([])).count == 1 && parseHistoryCSV(historyCSV([])).isEmpty)
        assert("empty history json: an empty array, not null or nothing",
               ((try? JSONSerialization.jsonObject(with: Data(historyJSON([]).utf8))) as? [Any])?.isEmpty == true)
        assert("empty passwords: header only, and PasswordImport reads it as zero entries",
               (try? PasswordImport.parse(passwordsCSV([])).entries.count) == 0)
        assert("a truncated file parses to nothing rather than crashing",
               parseNetscape("<!DOCTYPE NETSCAPE-Bookmark-file-1>\n<DL><p>\n    <DT><A HREF=").isEmpty)

        // MARK: writing real files

        // The one thing the string assertions cannot cover: bytes actually landing on disk,
        // with the encoding and permissions claimed above.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-export-check-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let brokenDB = dir.appendingPathComponent("broken.db").path
        var broken: OpaquePointer?
        sqlite3_open(brokenDB, &broken)
        sqlite3_exec(broken, "CREATE TABLE unrelated (id INTEGER)", nil, nil, nil)
        sqlite3_close(broken)
        assert("database read: a missing export table throws instead of becoming an empty export",
               (try? rows("SELECT url, title, at FROM bookmarks", path: brokenDB)) == nil)

        let steppingDB = dir.appendingPathComponent("step-error.db").path
        var stepping: OpaquePointer?
        sqlite3_open(steppingDB, &stepping)
        sqlite3_exec(stepping, """
            CREATE TABLE visits (id INTEGER PRIMARY KEY, url TEXT, title TEXT, at REAL);
            INSERT INTO visits VALUES (1, 'https://one.test', 'One', 1);
            INSERT INTO visits VALUES (2, 'https://two.test', 'Two', 2);
            """, nil, nil, nil)
        sqlite3_close(stepping)
        assert("database read: a complete real SQLite snapshot returns every row",
               (try? rows("SELECT url, title, at FROM visits ORDER BY id", path: steppingDB)).map(\.count) == 2)
        let runtimeError = """
            SELECT url, title, CASE WHEN id = 2 THEN abs(-9223372036854775808) ELSE at END
            FROM visits ORDER BY id
            """
        assert("database read: an error after the first row throws instead of exporting a partial list",
               (try? rows(runtimeError, path: steppingDB)) == nil)
        assert("database read: a failed snapshot rolls back and leaves the database readable",
               (try? rows("SELECT url, title, at FROM visits ORDER BY id", path: steppingDB)).map(\.count) == 2)

        // The stamp is the user's local date, not UTC — a file saved on the evening of the
        // 14th in Istanbul is dated the 14th — so the assertion is on the shape, not on a
        // fixed string that would only pass in one time zone.
        let file = dir.appendingPathComponent(defaultName(.bookmarks, on: Date(timeIntervalSince1970: 1_700_000_000)))
        assert("save panel: the default filename carries the date and the extension",
               file.lastPathComponent.range(of: "^vane-bookmarks-2023-11-1[45]\\.html$",
                                            options: .regularExpression) != nil)
        assert("save panel: the password export's filename says PLAINTEXT out loud",
               defaultName(.passwords).contains("PLAINTEXT") && defaultName(.passwords).hasSuffix(".csv"))
        let wrote = (try? write(html, to: file)) != nil
        let readBack = try? String(contentsOf: file, encoding: .utf8)
        assert("written file: reads back as UTF-8, byte-identical", wrote && readBack == html)
        assert("written file: the bytes on disk start with the doctype, no BOM",
               (try? Data(contentsOf: file))?.starts(with: Array("<!DOCTYPE".utf8)) == true)
        assert("written file: parses back out of the file itself",
               parseNetscape(readBack ?? "").count == 3)

        let secret = dir.appendingPathComponent("passwords.csv")
        let wroteSecret = (try? write(pwText, to: secret, secret: true)) != nil
        let mode = (try? FileManager.default.attributesOfItem(atPath: secret.path))?[.posixPermissions] as? NSNumber
        assert("written file: a password export is owner-read/write only (0600)",
               wroteSecret && mode?.int16Value == 0o600)

        return out
    }
}
