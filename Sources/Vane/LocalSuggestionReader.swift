import Foundation
import SQLite3
import VaneCore

/// Reads and cancellable scans own a connection away from the input actor.
package actor LocalSuggestionReader {
    package static let debounce = Duration.milliseconds(75)
    private let path: String
    private nonisolated(unsafe) var db: OpaquePointer?

    init(path: String) { self.path = path }
    deinit { sqlite3_close(db) }

    private func connect() -> Bool {
        guard !Task.isCancelled else { return false }
        if db == nil {
            guard path != ":memory:",
                  sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
                sqlite3_close(db); db = nil
                return false
            }
        }
        sqlite3_progress_handler(db, 1000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        return true
    }

    func suggest(_ query: String, limit: Int = 8, scopedTo engine: SearchEngine? = nil) -> [Suggestion] {
        guard connect() else { return [] }
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        return Self.read(db, query: query, limit: limit, scopedTo: engine)
    }

    /// Pages whose host starts with this letter, most visited first.
    func mostVisited(startingWith letter: String) -> [String] {
        guard connect() else { return [] }
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        return Self.mostVisited(db, startingWith: letter)
    }
    nonisolated static func mostVisited(_ db: OpaquePointer?, startingWith letter: String) -> [String] {
        guard let db, letter.count == 1, letter.allSatisfy({ $0.isLetter || $0.isNumber }) else { return [] }
        var urls: [String] = []
        rows(db, sql: """
            SELECT url FROM visits WHERE url LIKE 'https://www.' || ?1 OR url LIKE 'http://www.' || ?1
                OR (url LIKE 'https://' || ?1 AND url NOT LIKE 'https://www.%')
                OR (url LIKE 'http://' || ?1 AND url NOT LIKE 'http://www.%')
            GROUP BY url ORDER BY COUNT(*) DESC, MAX(at) DESC, url LIMIT ?2
            """, pattern: letter + "%", limit: 8) { urls.append(text($0, 0)) }
        return Task.isCancelled ? [] : urls
    }

    nonisolated static let frequentSiteAggregates = """
        SELECT url, COUNT(*) AS hits, MAX(at) AS latest FROM visits
        WHERE url LIKE 'https://%' OR url LIKE 'http://%' GROUP BY url
        """

    func frequentSites(limit: Int) -> [Suggestion] {
        guard limit > 0, connect(), let db else { return [] }
        // Keep the schema check and SELECT on one read snapshot: a concurrent
        // clear can otherwise remove the table between them.
        let began = sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK
        defer {
            sqlite3_progress_handler(db, 0, nil, nil)
            if began { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        }
        guard began else { return [] }
        var check: OpaquePointer?
        let lookup = "SELECT 1 FROM sqlite_schema WHERE type='table' AND name='visit_rank'"
        guard sqlite3_prepare_v2(db, lookup, -1, &check, nil) == SQLITE_OK else { return [] }
        let status = sqlite3_step(check)
        sqlite3_finalize(check)
        guard status == SQLITE_ROW || status == SQLITE_DONE else { return [] }
        let source = status == SQLITE_ROW ? "visit_rank" : "(\(Self.frequentSiteAggregates))"
        var sites: [Suggestion] = []
        Self.rows(db, sql: """
            SELECT ranked.url, (
                SELECT title FROM visits WHERE url = ranked.url
                ORDER BY at DESC, id DESC LIMIT 1
            )
            FROM \(source) AS ranked
            ORDER BY ranked.hits DESC, ranked.latest DESC, ranked.url LIMIT ?2
            """, pattern: "", limit: limit) {
            sites.append(Suggestion(url: Self.text($0, 0), title: Self.text($0, 1), bookmarked: false))
        }
        return Task.isCancelled ? [] : sites
    }

    func history(_ query: String, limit: Int, interval: DateInterval?) -> [Visit] {
        guard connect() else { return [] }
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        return Self.readHistory(db, query: query, limit: limit, interval: interval)
    }

    func bookmarks(_ query: String, folderID: String?, unfiledOnly: Bool, limit: Int) -> [Bookmark] {
        guard connect() else { return [] }
        defer { sqlite3_progress_handler(db, 0, nil, nil) }
        return Self.readBookmarks(db, query: query, folderID: folderID,
                                  unfiledOnly: unfiledOnly, limit: limit)
    }

    private final class Context {
        let match: SearchMatch
        let engine: SearchEngine?
        let fuzzy: Bool
        let scores = SearchScoreCache()
        init(_ query: String, engine: SearchEngine? = nil) {
            match = SearchMatch(query)
            self.engine = engine
            fuzzy = match.isFuzzy
        }
    }

    /// Compile the query once for the scalar function. SQLite ranks before LIMIT;
    /// an old exact match cannot be excluded by an arbitrary recent candidate cap.
    private nonisolated static func ranked<T>(_ db: OpaquePointer, query: String,
                                             engine: SearchEngine? = nil,
                                             _ body: () -> T) -> T {
        let context = Context(query, engine: engine)
        sqlite3_create_function_v2(db, "vane_match", 2, SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            Unmanaged.passUnretained(context).toOpaque(), { ctx, _, values in
                guard let ctx, let values, let data = sqlite3_user_data(ctx) else { return }
                let context = Unmanaged<Context>.fromOpaque(data).takeUnretainedValue()
                if context.engine == nil,
                   let plain = context.match.plainPage(title: LocalSuggestionReader.bytes(values[0]),
                                                               url: LocalSuggestionReader.bytes(values[1]), fuzzy: context.fuzzy) {
                    return sqlite3_result_int(ctx, Int32(plain ?? -1))
                }
                let title = sqlite3_value_text(values[0]).map { String(cString: $0) } ?? ""
                let url = sqlite3_value_text(values[1]).map { String(cString: $0) } ?? ""
                let score = context.scores.score(title: title, url: url) {
                    if let engine = context.engine, !Bangs.contains(URL(string: url), in: engine) {
                        return -1
                    }
                    return context.match.page(title: title, url: url, fuzzy: context.fuzzy) ?? -1
                }
                sqlite3_result_int(ctx, Int32(score))
            }, nil, nil, nil)
        defer {
            sqlite3_create_function_v2(db, "vane_match", 2, SQLITE_UTF8, nil, nil, nil, nil, nil)
            withExtendedLifetime(context) {}
        }
        return body()
    }

    private nonisolated static func bytes(_ value: OpaquePointer?) -> UnsafeBufferPointer<UInt8> {
        // The text first: asking for it is what settles how many bytes there are.
        let text = sqlite3_value_text(value)
        return UnsafeBufferPointer(start: text, count: text == nil ? 0 : Int(sqlite3_value_bytes(value)))
    }

    private nonisolated static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
    }

    private nonisolated static func rows(_ db: OpaquePointer, sql: String, pattern: String,
                                        limit: Int, interval: DateInterval? = nil,
                                        folderID: String? = nil, wordPattern: String? = nil,
                                        until done: () -> Bool = { false },
                                        _ row: (OpaquePointer) -> Void) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, pattern, -1, transient)
        sqlite3_bind_int64(statement, 2, Int64(limit))
        if let interval {
            sqlite3_bind_double(statement, 3, interval.start.timeIntervalSince1970)
            sqlite3_bind_double(statement, 4, interval.end.timeIntervalSince1970)
        } else if let folderID {
            sqlite3_bind_text(statement, 3, folderID, -1, transient)
        }
        if let wordPattern { sqlite3_bind_text(statement, 5, wordPattern, -1, transient) }
        while !done(), sqlite3_step(statement) == SQLITE_ROW {
            guard !Task.isCancelled else { return }
            row(statement)
        }
    }

    /// A field with more bytes than characters holds something other than ASCII, whose case
    /// and accents LIKE cannot fold. Counting is several times faster than a GLOB for the same.
    private nonisolated static let candidates = """
        (url LIKE ?1 ESCAPE '\\' OR title LIKE ?1 ESCAPE '\\'
         OR octet_length(url) <> length(url) OR octet_length(title) <> length(title))
        """
    /// The same for a ranked search, where a page may have the words in another order (`?5`).
    private nonisolated static func rankedCandidates(_ match: SearchMatch) -> String {
        match.wordPattern == nil ? candidates : "(\(candidates) OR url LIKE ?5 ESCAPE '\\' OR title LIKE ?5 ESCAPE '\\')"
    }

    nonisolated static func readBookmarks(_ db: OpaquePointer?, query: String, folderID: String?,
                                         unfiledOnly: Bool, limit: Int) -> [Bookmark] {
        guard let db, !Task.isCancelled else { return [] }
        // Folded the way palette history search folds, so "cafe" finds "Café". LIKE only
        // folds ASCII case: non-ASCII rows are candidates too, and the fold decides. Of several
        // words LIKE looks for the longest: they may be in any order.
        let q = SearchMatch.fold(query).split(whereSeparator: \.isWhitespace).max { $0.count < $1.count } ?? ""
        let like = "%" + q.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_") + "%"
        // iCloud can bring a bookmark whose folder another Mac deleted: it counts as unfiled.
        let folder = "SELECT f.id FROM bookmark_folders f WHERE f.id = bookmarks.folder_id"
        var clauses: [String] = []
        if !q.isEmpty { clauses.append(candidates) }
        if folderID != nil { clauses.append("folder_id = ?3") }
        else if unfiledOnly { clauses.append("NOT EXISTS (\(folder))") }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        var out: [Bookmark] = []
        rows(db, sql: "SELECT id, url, title, at, (\(folder)) FROM bookmarks\(whereSQL) ORDER BY at DESC LIMIT ?2",
             pattern: like, limit: q.isEmpty ? limit : -1, folderID: folderID,
             until: { limit >= 0 && out.count >= limit }) {
            let url = text($0, 1), title = text($0, 2)
            guard q.isEmpty || TextMatch.hasWords(of: query, in: [url, title]) else { return }
            let folder = sqlite3_column_type($0, 4) == SQLITE_NULL ? nil : text($0, 4)
            out.append(Bookmark(id: sqlite3_column_int64($0, 0), url: url, title: title,
                                at: Date(timeIntervalSince1970: sqlite3_column_double($0, 3)),
                                folderID: folder))
        }
        return Task.isCancelled ? [] : out
    }

    nonisolated static func read(_ db: OpaquePointer?, query: String, limit: Int,
                                scopedTo engine: SearchEngine? = nil) -> [Suggestion] {
        let match = SearchMatch(query)
        guard let db, match.query.count >= 2, limit > 0 else { return [] }
        struct Hit {
            var suggestion: Suggestion
            let score: Int
            let hits: Int
            let last: Double
        }
        var hits: [Hit] = []
        let candidates = rankedCandidates(match)
        ranked(db, query: query, engine: engine) {
            rows(db, sql: """
                WITH scored AS MATERIALIZED (
                    SELECT url, title, at, vane_match(title, url) AS score
                    FROM bookmarks WHERE \(candidates))
                SELECT url, title, score, 0, at FROM scored WHERE score >= 0
                ORDER BY score DESC, at DESC, url LIMIT ?2
                """, pattern: match.candidatePattern, limit: limit, wordPattern: match.wordPattern) {
                    hits.append(Hit(suggestion: Suggestion(url: text($0, 0), title: text($0, 1), bookmarked: true),
                                    score: Int(sqlite3_column_int($0, 2)), hits: 0,
                                    last: sqlite3_column_double($0, 4)))
                }
            // Aggregate matching visits once, then recover titles only for the top
            // pages. A bounded recent probe usually finds the winning visit through
            // visits_url_at; the scored fallback preserves ancient titles without
            // rescanning rejected visits. Ranking itself always sees the full history.
            rows(db, sql: """
                WITH scored AS MATERIALIZED (
                    SELECT id, url, at, vane_match(title, url) AS score
                    FROM visits WHERE \(candidates)),
                pages AS MATERIALIZED (
                    SELECT url, MAX(score) AS score, COUNT(*) AS hits, MAX(at) AS last,
                           EXISTS(SELECT 1 FROM bookmarks b WHERE b.url = scored.url) AS bookmarked
                    FROM scored WHERE score >= 0 GROUP BY url
                    ORDER BY score DESC, bookmarked DESC, hits DESC, last DESC, url LIMIT ?2)
                SELECT url, (
                    SELECT title FROM visits
                    WHERE id = COALESCE((
                        SELECT id FROM (
                            SELECT id, url, title, at FROM visits WHERE url = pages.url
                            ORDER BY at DESC, id DESC LIMIT 32)
                        WHERE \(candidates) AND vane_match(title, url) = pages.score
                        ORDER BY at DESC, id DESC LIMIT 1), (
                        SELECT id FROM scored AS matched
                        WHERE matched.url = pages.url AND matched.score = pages.score
                        ORDER BY matched.at DESC, matched.id DESC LIMIT 1))
                    ), score, hits, last, bookmarked
                FROM pages
                ORDER BY score DESC, bookmarked DESC, hits DESC, last DESC, url LIMIT ?2
                """, pattern: match.candidatePattern, limit: limit, wordPattern: match.wordPattern) {
                    hits.append(Hit(suggestion: Suggestion(url: text($0, 0), title: text($0, 1),
                                                       bookmarked: sqlite3_column_int($0, 5) != 0),
                                    score: Int(sqlite3_column_int($0, 2)), hits: Int(sqlite3_column_int($0, 3)),
                                    last: sqlite3_column_double($0, 4)))
                }
        }
        guard !Task.isCancelled else { return [] }
        let bookmarked = Set(hits.filter { $0.suggestion.bookmarked }.map { $0.suggestion.url })
        hits.sort {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.suggestion.bookmarked != $1.suggestion.bookmarked { return $0.suggestion.bookmarked }
            if $0.hits != $1.hits { return $0.hits > $1.hits }
            if $0.last != $1.last { return $0.last > $1.last }
            return $0.suggestion.url < $1.suggestion.url
        }
        var seen = Set<String>()
        return Array(hits.compactMap { hit -> Suggestion? in
            guard seen.insert(hit.suggestion.url).inserted else { return nil }
            return Suggestion(url: hit.suggestion.url, title: hit.suggestion.title,
                              bookmarked: bookmarked.contains(hit.suggestion.url))
        }.prefix(limit))
    }

    nonisolated static func readHistory(_ db: OpaquePointer?, query: String, limit: Int,
                                       interval: DateInterval? = nil) -> [Visit] {
        guard let db, limit > 0 else { return [] }
        let match = SearchMatch(query)
        var visits: [Visit] = []
        let dates = interval == nil ? "" : "AND at >= ?3 AND at < ?4"
        let collect: (OpaquePointer) -> Void = {
            visits.append(Visit(id: sqlite3_column_int64($0, 0), url: text($0, 1), title: text($0, 2),
                                at: Date(timeIntervalSince1970: sqlite3_column_double($0, 3))))
        }
        if match.query.isEmpty {
            // Browse the date index directly. Opening History must not score or sort
            // the whole database to show its newest five hundred visits.
            rows(db, sql: "SELECT id, url, title, at FROM visits WHERE 1 \(dates) ORDER BY at DESC, id DESC LIMIT ?2",
                 pattern: "%", limit: limit, interval: interval, collect)
        } else {
            let candidates = rankedCandidates(match)
            ranked(db, query: query) {
                rows(db, sql: """
                    WITH scored AS MATERIALIZED (
                        SELECT id, at, vane_match(title, url) AS score
                        FROM visits WHERE \(candidates) \(dates)),
                    best AS MATERIALIZED (
                        SELECT id, at, score FROM scored WHERE score >= 0
                        ORDER BY score DESC, at DESC, id DESC LIMIT ?2)
                    SELECT visits.id, visits.url, visits.title, visits.at
                    FROM best JOIN visits ON visits.id = best.id
                    ORDER BY best.score DESC, best.at DESC, best.id DESC
                    """, pattern: match.candidatePattern, limit: limit, interval: interval,
                     wordPattern: match.wordPattern, collect)
            }
        }
        return Task.isCancelled ? [] : visits
    }
}
