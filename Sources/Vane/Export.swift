import AppKit
import Security
import SQLite3
import UniformTypeIdentifiers

/// Getting your data back out. Vane can import bookmarks, history and passwords; a browser
/// that can only take data in is a trap, so this is the other direction.
///
/// Formats are chosen for what *other* software already reads, not for what is convenient
/// here: Netscape bookmark HTML (Chrome, Safari, Firefox and Edge all import it), CSV in the
/// exact shape `PasswordImport` accepts, and JSON for anything that wants to script over it.
/// ponytail: string building and one NSSavePanel. No writer library, no template engine, no
/// SwiftUI — an export is a file, and a file is a String plus `write(to:)`.
///
/// Everything is per profile. `Store` holds no dates on the way out (`bookmarks()` drops
/// `at`), so the rows are read straight from the profile's SQLite file with a second
/// read-only connection. ponytail: that duplicates two SELECTs rather than widening Store's
/// API for one caller; if a third caller ever needs dated rows, move it into Store.
package enum Export {

    package enum Kind: Sendable {
        case bookmarks, historyJSON, historyCSV, passwords
    }

    /// `&` first, or every entity written after it gets double-escaped. Quotes are escaped
    /// because the same helper writes attribute values; apostrophes are left alone, which is
    /// safe inside double-quoted attributes and is what Chrome's own export does.
    /// `.literal`: a plain search treats `<` + U+0301 as one character and skips it.
    package static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;", options: .literal)
         .replacingOccurrences(of: "<", with: "&lt;", options: .literal)
         .replacingOccurrences(of: ">", with: "&gt;", options: .literal)
         .replacingOccurrences(of: "\"", with: "&quot;", options: .literal)
    }
}
