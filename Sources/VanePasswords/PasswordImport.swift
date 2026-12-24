import Foundation
import vane

// Moved from Sources/Vane/ImportShared.swift: the password CSV reader. `PasswordImport.Failure`
// stays in vane, which reports import errors with it.

/// RFC 4180. Not hand-rolled splitting on commas: passwords legitimately contain commas,
/// quotes and newlines, and a naive split silently corrupts exactly the entries you would
/// least like corrupted.
package enum CSV {
    package static func rows(_ text: String) -> [[String]] { (try? parse(text)) ?? [] }

    /// Validate the whole document before a caller saves any credentials. Errors identify
    /// structure only, never field contents (even a malformed header may contain a secret).
    package static func parse(_ input: String, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> [[String]] {
        // Unicode scalars, not Characters: a comma or quote followed by a combining mark or a
        // zero-width joiner is one Character, and the separator would vanish into the field.
        let text = Array((input.hasPrefix("\u{FEFF}") ? String(input.dropFirst()) : input).unicodeScalars)
        var rows: [[String]] = [], row: [String] = [], field = String.UnicodeScalarView()
        var quoted = false, closed = false
        var i = 0
        func finishField() { row.append(String(field)); field = String.UnicodeScalarView(); closed = false }
        while i < text.count {
            if i & 4095 == 0 { try checkCancellation() }
            let c = text[i]
            if quoted {
                if c == "\"" {
                    if i + 1 < text.count, text[i + 1] == "\"" { field.append("\""); i += 1 }
                    else { quoted = false; closed = true }
                } else { field.append(c) }
            } else if c == "," {
                finishField()
            } else if Character(c).isNewline {
                if c == "\r", i + 1 < text.count, text[i + 1] == "\n" { i += 1 }
                finishField(); rows.append(row); row = []
            } else if c == "\"", field.isEmpty, !closed {
                quoted = true
            } else {
                guard !closed, c != "\"" else {
                    throw PasswordImport.Failure("Malformed CSV quoting.")
                }
                field.append(c)
            }
            i += 1
        }
        guard !quoted else { throw PasswordImport.Failure("The CSV has an unfinished quoted field.") }
        finishField(); rows.append(row)
        return rows.filter { $0.contains { !$0.isEmpty } }
    }
}

/// Import saved logins from any browser's password export. Chrome, Edge, Brave, Opera,
/// Vivaldi, Arc, Firefox, Safari and the macOS Passwords app all export this shape, and so
/// do 1Password and Bitwarden — so the column names vary but the file does not.
/// ponytail: no reading Chrome's Login Data + Safe Storage key, no Firefox NSS. One parser,
/// no crypto, and it does not break the next time a vendor changes its at-rest format.
extension PasswordImport {
    package struct Entry: Sendable {
        package let origin: PasswordOrigin
        package let account: String, password: String
        package var host: String { origin.host }
        package init(host: String, account: String, password: String) {
            self.init(origin: PasswordOrigin(host: host), account: account, password: password)
        }
        package init(origin: PasswordOrigin, account: String, password: String) {
            self.origin = origin; self.account = account; self.password = password
        }
    }

    private static let urlNames      = ["url", "website url", "login_uri", "web site", "hostname"]
    private static let accountNames  = ["username", "user name", "login_username", "login", "email"]
    private static let passwordNames = ["password", "login_password"]

    /// Returns the usable entries plus the count of rows dropped (no password, or no host).
    package static func parse(_ text: String, checkCancellation: () throws -> Void = { try Task.checkCancellation() }) throws -> (entries: [Entry], skipped: Int) {
        let rows = try CSV.parse(text, checkCancellation: checkCancellation)
        guard let header = rows.first else { throw Failure("the file is empty") }
        let cols = header.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        func index(_ names: [String]) -> Int? { cols.firstIndex { names.contains($0) } }
        guard let u = index(urlNames), let p = index(passwordNames) else {
            throw Failure("no url/password columns found")
        }
        // In order of preference, whatever order the file has them in: a row's email counts
        // only when its username is empty.
        let accounts = accountNames.compactMap { cols.firstIndex(of: $0) }
        // Bitwarden writes every URI of a login into its one `login_uri` cell, joined by
        // commas. Only there is a comma a separator: Chrome's `url` keeps it as part of a query.
        let joinsURIs = cols[u] == "login_uri"

        var entries: [Entry] = [], skipped = 0
        for row in rows.dropFirst() {
            try checkCancellation()
            guard row.count <= header.count else { throw Failure("A CSV row has more fields than its header. Check its quoting.") }
            func field(_ i: Int?) -> String {
                guard let i, i < row.count else { return "" }
                return row[i]
            }
            let password = unquoted(field(p)), account = unquoted(accounts.map(field).first { !$0.isEmpty } ?? "")
            let origins = origins(from: field(u), joined: joinsURIs)
            guard !password.isEmpty, !origins.isEmpty else { skipped += 1; continue }
            for origin in origins { entries.append(Entry(origin: origin, account: account, password: password)) }
        }
        return (entries, skipped)
    }

    /// A cell a spreadsheet would read as a formula: one starting, after any blanks, with
    /// = + - or @, or with a tab or line break. One starting with an apostrophe before such
    /// a cell counts too, so `quoted` and `unquoted` undo each other exactly.
    static func readsAsFormula(_ value: Substring) -> Bool {
        if value.first == "'" { return readsAsFormula(value.dropFirst()) }
        let blanks = value.prefix(while: \.isWhitespace)
        if blanks.contains(where: { $0 == "\t" || $0 == "\r" || $0 == "\n" || $0 == "\r\n" }) { return true }
        return value.dropFirst(blanks.count).first.map { "=+-@".contains($0) } ?? false
    }

    /// The export's form of a cell: an apostrophe in front when a spreadsheet would read
    /// it as a formula, so it opens as text.
    package static func quoted(_ value: String) -> String {
        readsAsFormula(value[...]) ? "'" + value : value
    }

    /// The saved value of a cell `quoted` wrote.
    package static func unquoted(_ value: String) -> String {
        value.first == "'" && readsAsFormula(value.dropFirst()) ? String(value.dropFirst()) : value
    }

    /// One origin per distinct web site in the cell, in order. A login Bitwarden keeps for
    /// several sites is saved for each of them, the way it fills on each of them; a URI that
    /// is no web origin (an Android app, say) is passed over rather than costing the row.
    static func origins(from cell: String, joined: Bool) -> [PasswordOrigin] {
        var seen = Set<PasswordOrigin>()
        // A comma inside one URI's query splits off a piece like "email": keep a split-off
        // piece only if it looks like a site of its own (a scheme or a dot).
        let pieces = joined ? cell.split(separator: ",").map(String.init) : [cell]
        return pieces.enumerated()
            .filter { $0.offset == 0 || $0.element.contains("://") || $0.element.contains(".") }
            .compactMap { origin(from: $0.element) }
            .filter { seen.insert($0).inserted }
    }

    /// Exports write anything from "https://site.com/login" to a bare "site.com".
    private static func origin(from raw: String) -> PasswordOrigin? {
        let raw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: raw.contains("://") ? raw : "https://" + raw)
        return url.flatMap(PasswordOrigin.init(url:))
    }

    @discardableResult
    package static func importFile(_ url: URL, existing: @autoclosure () -> Set<String> = [],
                           save: (Entry) -> Bool = {
                               Passwords.save(origin: $0.origin, account: $0.account,
                                              password: $0.password, replacingExisting: false)
                           }) throws -> (imported: Int, skipped: Int, failed: Int) {
        try importFile(url, existing: existing(), checkCancellation: { try Task.checkCancellation() }, save: save)
    }

    @discardableResult
    package static func importFile(_ url: URL, existing: @autoclosure () -> Set<String> = [],
                           checkCancellation: () throws -> Void,
                           save: (Entry) -> Bool = {
                               Passwords.save(origin: $0.origin, account: $0.account,
                                              password: $0.password, replacingExisting: false)
                           }) throws -> (imported: Int, skipped: Int, failed: Int) {
        let text = try ImportWork.readText(url, checkCancellation: checkCancellation)
        let parsed = try parse(text, checkCancellation: checkCancellation)
        var imported = 0, skipped = parsed.skipped, failed = 0
        var saved = existing()
        for entry in parsed.entries {
            try checkCancellation()
            let key = entry.origin.key(account: entry.account)
            guard !saved.contains(key) else { skipped += 1; continue }
            if save(entry) { imported += 1; saved.insert(key) }
            else { failed += 1 }
        }
        return (imported, skipped, failed)
    }
}
