import Foundation
import SQLite3
import vane

/// Firefox-family `cookies.sqlite` (Firefox, Zen, Floorp, LibreWolf, Waterfox). Values are
/// plaintext, so no Keychain is involved. Rows become `ChromiumCookies.Row`s so they share
/// its validation and verified publication.
enum FirefoxCookies {
    static func file(at profile: URL) -> URL? {
        let file = profile.appendingPathComponent("cookies.sqlite")
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Rows with any origin attribute (containers, private browsing, first-party isolation,
    /// partitioning) are skipped: one Vane profile has one cookie jar, and mapping them would
    /// leak a container's sign-in into every Space.
    static func open(at profile: URL) throws -> ChromiumCookies.Opened {
        guard let file = file(at: profile) else { throw BrowserImport.Failure("No cookie database was found.") }
        return try BrowserImport.snapshot(file) { db in
            var columns = Set<String>()
            try BrowserImport.query(db: db, file: file, sql: "PRAGMA table_info(moz_cookies)") { columns.insert(text($0, 1)) }
            let required: Set<String> = ["name", "value", "host", "path", "expiry", "isSecure", "isHttpOnly",
                                         "sameSite", "originAttributes"]
            guard required.isSubset(of: columns) else {
                throw BrowserImport.Failure("The cookie database is missing required security or lifetime fields; no cookies were read.")
            }
            let partitioned = columns.contains("isPartitionedAttributeSet") ? "isPartitionedAttributeSet" : "0"
            var result = ChromiumCookies.Opened()
            try BrowserImport.query(db: db, file: file, sql: """
                SELECT host, name, path, value, expiry, isSecure, isHttpOnly, sameSite, originAttributes, \(partitioned)
                FROM moz_cookies ORDER BY id
                """) {
                guard let row = row($0), let cookie = ChromiumCookies.cookie(row, value: row.plaintext) else {
                    result.skipped += 1; return
                }
                result.cookies.append(cookie)
            }
            return result
        }
    }

    /// nil for a row Vane must not import; malformed fields fail closed in `cookie`.
    static func row(_ st: OpaquePointer) -> ChromiumCookies.Row? {
        guard (sqlite3_column_type(st, 8) == SQLITE_NULL || text(st, 8).isEmpty),
              sqlite3_column_int64(st, 9) == 0 else { return nil }
        // Embedded NULs would truncate under `String(cString:)`; reject rather than shorten.
        let textValid = [0, 1, 2, 3].allSatisfy {
            sqlite3_column_type(st, Int32($0)) == SQLITE_TEXT
                && text(st, Int32($0)).utf8.count == Int(sqlite3_column_bytes(st, Int32($0)))
        }
        let flagsValid = [5, 6].allSatisfy {
            sqlite3_column_type(st, Int32($0)) == SQLITE_INTEGER && (0...1).contains(sqlite3_column_int64(st, Int32($0)))
        }
        // Firefox 0 is "None or unset"; both behave as no SameSite in WebKit. 256 is newer
        // Firefox's explicit "unset".
        let sameSite: Int? = switch sqlite3_column_int64(st, 7) { case 0, 256: -1; case 1: 1; case 2: 2; default: nil }
        let expiry = sqlite3_column_int64(st, 4)
        guard sqlite3_column_type(st, 4) == SQLITE_INTEGER, expiry > 0, let sameSite else { return nil }
        // Firefox stored seconds until it switched to milliseconds. Old uncapped seconds reach
        // year 9999 (2.5e11); any unexpired millisecond value is past 1e12 (year 2001).
        // Older Firefox kept uncapped lifetimes; Foundation caps at 400 days and the strict
        // round trip in `cookie` would then skip the row. Clamp just inside, as Firefox now does.
        let seconds = min(expiry > 1_000_000_000_000 ? expiry / 1000 : expiry,
                          Int64(Date().timeIntervalSince1970) + 399 * 86_400)
        return .init(host: text(st, 0), name: text(st, 1), path: text(st, 2), value: Data(),
                     expires: (seconds + 11_644_473_600) * 1_000_000,
                     secure: sqlite3_column_int64(st, 5) == 1, httpOnly: sqlite3_column_int64(st, 6) == 1,
                     sameSite: sameSite, plaintext: text(st, 3), malformed: !textValid || !flagsValid)
    }

    private static func text(_ st: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(st, column).map { String(cString: $0) } ?? ""
    }
}
