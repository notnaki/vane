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

    /// A dated url. Bookmarks and history are the same three columns in this app.
    package struct Row: Equatable, Sendable {
        package let url: String
        package let title: String
        package let at: Date

        package init(url: String, title: String, at: Date) {
            self.url = url; self.title = title; self.at = at
        }
    }

    package struct BookmarkEntry: Equatable, Sendable {
        package let row: Row
        package let folder: String?
        package let importedAt: Date?

        package init(row: Row, folder: String?, importedAt: Date? = nil) {
            self.row = row; self.folder = folder; self.importedAt = importedAt
        }
    }

    package struct Failure: LocalizedError {
        package let errorDescription: String?
        package init(_ m: String) { errorDescription = m }
    }

    /// Keep all supported dates representable by the HTML integer and ISO-8601 writers.
    package static func usableEpoch(_ epoch: Double) -> Bool {
        epoch.isFinite && epoch >= -62_135_596_800 && epoch < 253_402_300_800 // years 0001–9999
    }

    // MARK: Bookmarks → Netscape HTML

    /// The format every browser reads, defined by Netscape in 1996 and never changed since:
    /// a doctype nobody validates, then a `<DL>` of `<DT><A HREF ADD_DATE>` entries.
    /// Vane stores one folder level; imported nested paths are exported as readable names.
    ///
    /// ADD_DATE is whole seconds since the unix epoch. Chrome reads a float here as garbage
    /// and shows 1970, so it is truncated to an Int rather than printed as a Double.
    package static func bookmarksHTML(_ rows: [Row]) -> String {
        bookmarksHTML(rows.map { BookmarkEntry(row: $0, folder: nil) })
    }

    package static func bookmarksHTML(_ entries: [BookmarkEntry]) -> String {
        var s = """
        <!DOCTYPE NETSCAPE-Bookmark-file-1>
        <!-- This is an automatically generated file.
             It will be read and overwritten.
             DO NOT EDIT! -->
        <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
        <TITLE>Bookmarks</TITLE>
        <H1>Bookmarks</H1>
        <DL><p>

        """
        func anchor(_ r: Row, indent: String) -> String {
            // The url is escaped too: a query string with a bare `&` is legal in a url and
            // illegal in an attribute, and browsers that re-serialize the file will mangle it.
            indent + "<DT><A HREF=\"\(escape(r.url))\" ADD_DATE=\"\(Int(exactly: r.at.timeIntervalSince1970.rounded(.towardZero)) ?? 0)\">"
                + escape(r.title) + "</A>\n"
        }
        for entry in entries where entry.folder == nil { s += anchor(entry.row, indent: "    ") }
        var orderedFolders: [String] = [], grouped: [String: [Row]] = [:]
        for entry in entries {
            guard let folder = entry.folder else { continue }
            if grouped[folder] == nil { orderedFolders.append(folder) }
            grouped[folder, default: []].append(entry.row)
        }
        for folder in orderedFolders {
            s += "    <DT><H3>\(escape(folder))</H3>\n    <DL><p>\n"
            for child in grouped[folder] ?? [] { s += anchor(child, indent: "        ") }
            s += "    </DL><p>\n"
        }
        s += "</DL><p>\n"
        return s
    }

    /// `&` first, or every entity written after it gets double-escaped. Quotes are escaped
    /// because the same helper writes attribute values; apostrophes are left alone, which is
    /// safe inside double-quoted attributes and is what Chrome's own export does.
    package static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
         .replacingOccurrences(of: "<", with: "&lt;")
         .replacingOccurrences(of: ">", with: "&gt;")
         .replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// One pass prevents an escaped literal such as &amp;lt; from being decoded twice.
    static func unescape(_ s: String) -> String {
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            guard bytes[i] == 38 else { out.append(bytes[i]); i += 1; continue }
            var end = i + 1
            while end < bytes.count, bytes[end] != 59, bytes[end] != 38 { end += 1 }
            guard end < bytes.count, bytes[end] == 59 else {
                out.append(contentsOf: bytes[i..<end]); i = end; continue
            }
            let token = bytes[(i + 1)..<end]
            var decoded: UnicodeScalar?
            if token.elementsEqual("amp".utf8) { decoded = "&" }
            else if token.elementsEqual("lt".utf8) { decoded = "<" }
            else if token.elementsEqual("gt".utf8) { decoded = ">" }
            else if token.elementsEqual("quot".utf8) { decoded = "\"" }
            else if token.elementsEqual("apos".utf8) { decoded = "'" }
            else if token.first == 35 {
                let hex = token.dropFirst().first == 120
                let digits = token.dropFirst(hex ? 2 : 1)
                var value: UInt32 = 0, valid = !digits.isEmpty
                for byte in digits {
                    let digit: UInt32
                    if (48...57).contains(byte) { digit = UInt32(byte - 48) }
                    else if hex, (65...70).contains(byte) { digit = UInt32(byte - 55) }
                    else if hex, (97...102).contains(byte) { digit = UInt32(byte - 87) }
                    else { valid = false; break }
                    let (product, overflow) = value.multipliedReportingOverflow(by: hex ? 16 : 10)
                    let (sum, addedOverflow) = product.addingReportingOverflow(digit)
                    guard !overflow, !addedOverflow else { valid = false; break }
                    value = sum
                }
                if valid, value != 0 { decoded = UnicodeScalar(value) }
            }
            if let decoded { out.append(contentsOf: String(decoded).utf8) }
            else { out.append(contentsOf: bytes[i...end]) }
            i = end + 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // A single forward lexer: an unfinished anchor/quote is consumed once, rather than
    // retrying a whole-document closing-tag regex from every subsequent opening tag.
    static let maximumBookmarkBytes = 64 * 1024 * 1024

    package static func parseNetscape(_ html: String) -> [Row] { parseNetscapeEntries(html).map(\.row) }

    package static func parseNetscapeEntries(_ html: String) -> [BookmarkEntry] {
        (try? netscapeEntries(html, validate: false)) ?? []
    }

    package static func checkedNetscapeEntries(_ html: String) throws -> [BookmarkEntry] {
        try netscapeEntries(html, validate: true)
    }

    private static func netscapeEntries(_ html: String, validate: Bool) throws -> [BookmarkEntry] {
        guard html.utf8.count <= maximumBookmarkBytes else {
            throw Failure("The bookmark HTML exceeds the 64 MiB import limit.")
        }
        let bytes = Array(html.utf8)
        func string(_ range: Range<Int>) -> String { String(decoding: bytes[range], as: UTF8.self) }
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) || (48...57).contains(c) }
        var folders: [String] = [], levels: [Bool] = [], pending: String?
        var out: [BookmarkEntry] = [], opened = 0, completed = 0
        var content: (name: String, attributes: String, start: Int)?
        var i = 0, malformed = false
        while i < bytes.count {
            guard bytes[i] == 60 else { i += 1; continue }
            if i + 3 < bytes.count, bytes[i...i + 3].elementsEqual([60, 33, 45, 45]) {
                i += 4
                while i + 2 < bytes.count, !bytes[i...i + 2].elementsEqual([45, 45, 62]) { i += 1 }
                guard i + 2 < bytes.count else { malformed = true; break }
                i += 3; continue
            }
            let tagStart = i
            i += 1
            let closing = i < bytes.count && bytes[i] == 47
            if closing { i += 1 }
            let nameStart = i
            while i < bytes.count, letter(bytes[i]) { i += 1 }
            let name = string(nameStart..<i).lowercased()
            let attributesStart = i
            var quote: UInt8?
            while i < bytes.count {
                let c = bytes[i]
                if let q = quote { if c == q { quote = nil } }
                else if c == 34 || c == 39 { quote = c }
                else if c == 62 { break }
                i += 1
            }
            guard i < bytes.count else { malformed = true; break }
            let attributes = string(attributesStart..<i)
            i += 1
            if name == "a" || name == "h3" {
                if !closing {
                    opened += 1
                    content = (name, attributes, i)
                } else if let active = content, active.name == name {
                    completed += 1
                    let title = unescape(string(active.start..<tagStart))
                    content = nil
                    if name == "h3" { pending = title }
                    else if let href = attribute("HREF", in: active.attributes) {
                        let at = attribute("ADD_DATE", in: active.attributes).flatMap(Double.init)
                            .flatMap { usableEpoch($0) ? Date(timeIntervalSince1970: $0) : nil }
                        out.append(BookmarkEntry(row: Row(url: unescape(href), title: title,
                            at: at ?? Date(timeIntervalSince1970: 0)),
                            folder: folders.isEmpty ? nil : folders.joined(separator: " / "), importedAt: at))
                    }
                }
            } else if name == "dl" {
                if closing {
                    guard let level = levels.popLast() else {
                        if validate { throw Failure("The bookmark HTML has an unmatched folder ending.") }
                        continue
                    }
                    if level { _ = folders.popLast() }
                } else if let folder = pending {
                    folders.append(folder); pending = nil; levels.append(true)
                } else { levels.append(false) }
            }
        }
        if validate, malformed || opened != completed || !levels.isEmpty || pending != nil {
            throw Failure("The bookmark HTML is truncated or has unfinished folders. No bookmarks were imported.")
        }
        return out
    }

    private static let attributeTokens = try! NSRegularExpression(
        pattern: #"(?:^|\s)([^\s="'<>]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)

    private static func attribute(_ name: String, in attributes: String) -> String? {
        let ns = attributes as NSString
        for match in attributeTokens.matches(in: attributes, range: NSRange(location: 0, length: ns.length)) {
            guard ns.substring(with: match.range(at: 1)).caseInsensitiveCompare(name) == .orderedSame else { continue }
            for group in 2...4 where match.range(at: group).location != NSNotFound {
                return ns.substring(with: match.range(at: group))
            }
        }
        return nil
    }
}
