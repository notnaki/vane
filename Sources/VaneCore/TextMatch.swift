import Foundation

/// Finding typed words in titles, names and addresses. Never by the Mac's or phone's own region:
/// in Turkish "I" is not the capital of "i", so "instagram" found no page named Instagram.
public enum TextMatch {
    /// `value` without case and accents, to compare with other folded text.
    public static func fold(_ value: String) -> String {
        // Most stored addresses and titles are ASCII. Avoid Foundation's Unicode
        // folding allocation on this hot path over large histories.
        if value.utf8.allSatisfy({ $0 < 128 }) { return value.lowercased() }
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                   locale: Locale(identifier: "en_US_POSIX")).lowercased()
        // Turkish ı is a letter of its own, not an accented one, and its capital is a plain I.
        guard folded.unicodeScalars.contains("ı") else { return folded }
        return folded.replacingOccurrences(of: "ı", with: "i")
    }

    /// Whether every word of `query` is in one of `fields`, ignoring case and accents: the plain
    /// search of the Library and of bookmarks. An empty query finds everything.
    public static func hasWords(of query: String, in fields: [String]) -> Bool {
        fold(query).split(whereSeparator: \.isWhitespace).allSatisfy { word in fields.contains { fold($0).contains(word) } }
    }
}
