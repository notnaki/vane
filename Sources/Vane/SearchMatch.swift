import Foundation

/// Shared relevance tiers. Usage and recency only break ties inside a tier, so an
/// exact page never disappears below a popular page containing the same words.
struct SearchMatch: Sendable {
    static let prefixFloor = 4_000_000 - 999
    static let wordFloor = 3_000_000 - 999
    let query: String
    private let characters: [Character]
    private let asciiQuery: [UInt8]?
    /// What the query says about addresses, read once rather than for every candidate.
    private let typesScheme: Bool, typesWWW: Bool, typesTrailingSlash: Bool
    /// The words of a query of several, for a page that has them all in another order.
    private let words: [SearchMatch]

    init(_ query: String) {
        self.query = Self.fold(query.trimmingCharacters(in: .whitespacesAndNewlines))
        characters = Array(self.query)
        asciiQuery = self.query.utf8.allSatisfy { $0 < 128 } ? Array(self.query.utf8) : nil
        typesScheme = self.query.contains("://")
        typesWWW = self.query.hasPrefix("www.")
        typesTrailingSlash = self.query.hasSuffix("/")
        let parts = self.query.split(whereSeparator: \.isWhitespace)
        words = parts.count > 1 ? parts.map { SearchMatch(String($0)) } : []
    }

    /// Whether every word of `query` is in one of `fields`, ignoring case and accents: the plain
    /// search of the Library and of bookmarks. An empty query finds everything.
    static func hasWords(of query: String, in fields: [String]) -> Bool {
        fold(query).split(whereSeparator: \.isWhitespace).allSatisfy { word in fields.contains { fold($0).contains(word) } }
    }

    static func fold(_ value: String) -> String {
        // Most stored addresses and titles are ASCII. Avoid Foundation's Unicode
        // folding allocation on this hot path over large histories.
        if value.utf8.allSatisfy({ $0 < 128 }) { return value.lowercased() }
        let folded = value.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                   locale: Locale(identifier: "en_US_POSIX")).lowercased()
        // Turkish ı is a letter of its own, not an accented one, and its capital is a plain I.
        guard folded.unicodeScalars.contains("ı") else { return folded }
        return folded.replacingOccurrences(of: "ı", with: "i")
    }

    func score(_ target: String, fuzzy: Bool = true) -> Int? {
        guard !query.isEmpty else { return 0 }
        return scoreFolded(Self.fold(target), fuzzy: fuzzy)
    }

    private func scoreFolded(_ target: String, fuzzy: Bool) -> Int? {
        guard !query.isEmpty else { return 0 }
        if let asciiQuery, asciiQuery.count <= 64, target.utf8.count <= 512,
           target.utf8.allSatisfy({ $0 < 128 && $0 != 13 }) {
            return Array(target.utf8).withUnsafeBufferPointer { bytes in
                literalScore(bytes, query: asciiQuery) ?? (fuzzy ? fuzzyScore(bytes, query: asciiQuery) : nil)
            }
        }
        let length = min(target.count, 999)
        if target == query { return 5_000_000 }
        if target.hasPrefix(query) { return 4_000_000 - length }
        if let first = target.range(of: query) {
            // Choose the best literal occurrence, not just the first one. A later
            // word start in "mydocs — docs" is stronger than the earlier mid-word hit.
            var occurrence: Range<String.Index>? = first
            while let range = occurrence {
                if range.lowerBound == target.startIndex {
                    return 3_000_000 - length
                }
                let before = target[target.index(before: range.lowerBound)]
                if !before.isLetter && !before.isNumber { return 3_000_000 - length }
                let next = target.index(after: range.lowerBound)
                occurrence = target.range(of: query, range: next..<target.endIndex)
            }
            return 2_000_000 - length
        }
        // Bound fuzzy work on pathological input; literal matching above is unlimited.
        guard fuzzy, characters.count <= 64 else { return nil }
        return fuzzyScore(Array(target.prefix(512)), query: characters, length: length) {
            $0.isLetter || $0.isNumber
        }
    }

    /// The common case needs byte comparisons, not Unicode collation or Character
    /// allocation. Long fields/queries and CRLF graphemes retain the Unicode path,
    /// bounding the byte substring scan and avoiding a full copy of long fields.
    private func literalScore(_ target: UnsafeBufferPointer<UInt8>, query: [UInt8]) -> Int? {
        let length = target.count
        guard length >= query.count, let start = target.baseAddress else { return nil }
        if memcmp(start, query, query.count) == 0 { return length == query.count ? 5_000_000 : 4_000_000 - length }
        var from = 1, literal = false
        // Choose the best occurrence, not just the first one, as above.
        while let found = memmem(start + from, length - from, query, query.count) {
            let i = start.distance(to: found.assumingMemoryBound(to: UInt8.self))
            if !Self.asciiWord(target[i - 1]) { return 3_000_000 - length }
            literal = true
            from = i + 1
        }
        return literal ? 2_000_000 - length : nil
    }

    /// Every word starts one of the page's, title or address: below any page with the query as
    /// typed, above one with only its letters. A word in a script without spaces may be anywhere.
    private func wordsScore(length: Int, _ literal: (SearchMatch) -> Int) -> Int? {
        guard !words.isEmpty,
              words.allSatisfy({ literal($0) >= ($0.asciiQuery == nil ? 1 : Self.wordFloor) }) else { return nil }
        return 1_500_000 - min(length, 999)
    }

    private func fuzzyScore(_ target: UnsafeBufferPointer<UInt8>, query: [UInt8]) -> Int? {
        fuzzyScore(Array(target), query: query, length: target.count, isWord: Self.asciiWord)
    }

    private static func asciiWord(_ c: UInt8) -> Bool {
        (97...122).contains(c) || (48...57).contains(c)
    }

    private func fuzzyScore<Element: Equatable>(_ t: [Element], query: [Element], length: Int,
                                                isWord: (Element) -> Bool) -> Int? {
        var next = 0
        for c in t where next < query.count {
            if c == query[next] { next += 1 }
        }
        guard next == query.count else { return nil }
        // Cache only matched positions: classifying every preceding Unicode
        // character costs more than a sparse query's original boundary checks.
        var boundaries = [Int](repeating: -1, count: t.count)
        // Best subsequence alignment, O(query × target) time and O(target) memory.
        // A later contiguous run must beat a greedy walk through earlier distractions.
        let missing = Int.min / 2
        var previous = [Int](repeating: missing, count: t.count)
        for (qi, c) in query.enumerated() {
            var current = [Int](repeating: missing, count: t.count)
            var best = missing
            for i in t.indices {
                if i > 0 { best = max(best, previous[i - 1]) }
                guard t[i] == c else { continue }
                if boundaries[i] < 0 {
                    boundaries[i] = i == 0 ? 12 : (isWord(t[i - 1]) ? 0 : 6)
                }
                let boundary = boundaries[i]
                if qi == 0 {
                    current[i] = 1 + boundary
                } else if best != missing {
                    let contiguous = i > 0 && previous[i - 1] != missing
                        ? previous[i - 1] + 8 : missing
                    current[i] = max(best, contiguous) + 1 + boundary
                }
            }
            previous = current
        }
        return 1_000_000 + min(previous.max() ?? 0, 9_999) * 100 - length
    }

    func page(title: String, url: String, fuzzy: Bool = true) -> Int? {
        var plainTitle = title, plainURL = url
        let plain = plainTitle.withUTF8 { title in
            plainURL.withUTF8 { plainPage(title: title, url: $0, fuzzy: fuzzy) }
        }
        return plain ?? page(foldedTitle: Self.fold(title), foldedURL: Self.fold(url), fuzzy: fuzzy)
    }

    /// The same score for a plain page, read from its bytes: a whole history is scored without
    /// making a string. The outer nil is a page or a query that needs the Unicode path.
    func plainPage(title: UnsafeBufferPointer<UInt8>, url: UnsafeBufferPointer<UInt8>, fuzzy: Bool) -> Int?? {
        guard let query = asciiQuery, 1...64 ~= query.count, title.count <= 512, url.count <= 512 else { return nil }
        return withUnsafeTemporaryAllocation(of: UInt8.self, capacity: title.count + url.count) { folded -> Int?? in
            var at = 0, needsUnicode = false
            for field in [title, url] {
                for byte in field {
                    if byte >= 128 || byte == 13 || byte == 0 { needsUnicode = true }
                    folded.initializeElement(at: at, to: 65...90 ~= byte ? byte | 0x20 : byte)
                    at += 1
                }
            }
            if needsUnicode { return nil }
            let fields = UnsafeBufferPointer(folded), url = fields[title.count...]
            // The conveniences `page(foldedTitle:foldedURL:)` allows an address.
            var address = url
            if !typesScheme {
                if address.starts(with: "https://".utf8) { address = address.dropFirst(8) }
                else if address.starts(with: "http://".utf8) { address = address.dropFirst(7) }
                if !typesWWW, address.starts(with: "www.".utf8) { address = address.dropFirst(4) }
            }
            if !typesTrailingSlash, address.last == UInt8(ascii: "/") { address = address.dropLast() }
            func best(_ score: (UnsafeBufferPointer<UInt8>, [UInt8]) -> Int?) -> Int? {
                let whole = address.count == url.count ? nil : score(UnsafeBufferPointer(rebasing: url), query)
                return [score(UnsafeBufferPointer(rebasing: fields[..<title.count]), query),
                        score(UnsafeBufferPointer(rebasing: address), query), whole].compactMap { $0 }.max()
            }
            // Any literal match beats every fuzzy one, so the costly alignment runs only for
            // a page with none.
            if let literal = best({ literalScore($0, query: $1) }) { return .some(literal) }
            let inWords = wordsScore(length: title.count) { word in
                let bytes: [UInt8] = word.asciiQuery ?? []
                return max(literalScore(UnsafeBufferPointer(rebasing: fields[..<title.count]), query: bytes) ?? 0,
                           literalScore(UnsafeBufferPointer(rebasing: url), query: bytes) ?? 0)
            }
            if let inWords { return .some(inWords) }
            return .some(fuzzy ? best { fuzzyScore($0, query: $1) } : nil)
        }
    }

    /// `page` over fields already passed through `fold`, for callers that fold a list once
    /// and match it on every keystroke.
    func page(foldedTitle: String, foldedURL: String, fuzzy: Bool = true) -> Int? {
        let titleScore = scoreFolded(foldedTitle, fuzzy: fuzzy)
        // Nothing can outrank an exact title.
        if titleScore == 5_000_000 { return titleScore }
        var address = foldedURL
        // Omitted scheme/www are address-bar conveniences, not changes to stored URLs.
        if !typesScheme {
            for prefix in ["https://", "http://"] where address.hasPrefix(prefix) {
                address.removeFirst(prefix.count)
                break
            }
            if address.hasPrefix("www."), !typesWWW { address.removeFirst(4) }
        }
        if address.hasSuffix("/") && !typesTrailingSlash { address.removeLast() }
        // Preserve the scoring pass's second Unicode fold: Foundation folding is
        // not idempotent for repeated combining marks. ASCII is already final.
        let normalized = address.utf8.allSatisfy { $0 < 128 } ? address : Self.fold(address)
        let urlScore = scoreFolded(normalized, fuzzy: fuzzy)
        let literalURLScore = address == foldedURL ? nil : scoreFolded(foldedURL, fuzzy: fuzzy)
        let inWords = wordsScore(length: foldedTitle.count) { word in
            max(word.scoreFolded(foldedTitle, fuzzy: false) ?? 0, word.scoreFolded(foldedURL, fuzzy: false) ?? 0)
        }
        return [titleScore, urlScore, literalURLScore, inWords].compactMap { $0 }.max()
    }

    /// Whether letters may match with others between them. One or two would match nearly
    /// every page there is.
    var isFuzzy: Bool { characters.count >= 3 }

    /// SQLite's LIKE is an inexpensive candidate pass, not the matcher. Non-ASCII
    /// fields also pass it so case/diacritic folding cannot hide a real match.
    var candidatePattern: String { pattern(separator: isFuzzy ? "%" : "") }
    /// What a page with the words in another order passes: the longest of them. Nil for one word.
    var wordPattern: String? { words.max { $0.characters.count < $1.characters.count }?.pattern(separator: "") }

    private func pattern(separator: String) -> String {
        let escaped = characters.map { c -> String in
            let s = String(c)
            return ["%", "_", "\\"].contains(s) ? "\\" + s : s
        }
        return "%" + escaped.joined(separator: separator) + "%"
    }
}
