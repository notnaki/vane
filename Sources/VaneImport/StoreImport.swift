import Foundation
import SQLite3
import vane

/// A browser import's destination transaction, moved out of Sources/Vane/Store.swift.
/// `Store` keeps the admission, the replay log and the bulk writer; the writer reaches this
/// through `StorageHooks.importBrowserData`. Import only, never per frame.
extension StorageHooks {
    /// Called by `ImportHooks.install()`.
    package static func installImport() {
        importBrowserData = { $0.importBrowserDataNow(visits: $1, bookmarks: $2, cancelled: $3) }
    }
}

extension StoreConnection {
    /// A browser profile import has one destination transaction across both categories.
    /// Only imported history is deduplicated: URL + exact timestamp identifies a visit;
    /// ordinary browsing still records every navigation via record().
    func importBrowserDataNow(visits: [(url: URL, title: String, at: Date)],
                              bookmarks: [BookmarkImportItem], cancelled: () -> Bool = { false })
        -> (history: Int, bookmarks: BookmarkImportResult)? {
        guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
        guard exec("BEGIN IMMEDIATE") else { historyFailure(); return nil }
        var committed = false
        defer {
            if !committed {
                if cancelled() {
                    lastHistoryError = "Import cancelled."
                    if sqlite3_get_autocommit(db) == 0, !exec("ROLLBACK") { historyFailure(rollingBack: true) }
                } else { historyFailure(rollingBack: true) }
            }
        }
        guard prepareVisitBatch(visits.count) else { return nil }
        // Imports deduplicate exact visits. Normal initialization supplies this index;
        // keep the worker fallback for connections opened without schema initialization.
        if !visits.isEmpty, !exec("CREATE INDEX IF NOT EXISTS visits_url_at ON visits(url, at)") { return nil }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, """
            INSERT INTO visits (url, title, at) SELECT ?, ?, ?
            WHERE NOT EXISTS (SELECT 1 FROM visits WHERE url = ? AND at = ?)
            """, -1, &statement, nil) == SQLITE_OK, let statement else { return nil }
        defer { sqlite3_finalize(statement) }
        var count = 0
        for visit in visits {
            guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
            let at = visit.at.timeIntervalSince1970
            guard at.isFinite,
                  bind([visit.url.absoluteString, visit.title, at, visit.url.absoluteString, at], to: statement),
                  sqlite3_step(statement) == SQLITE_DONE else { return nil }
            count += Int(sqlite3_changes(db))
            guard sqlite3_reset(statement) == SQLITE_OK, sqlite3_clear_bindings(statement) == SQLITE_OK else { return nil }
        }
        guard let marks = insertBookmarks(bookmarks, cancelled: cancelled), !cancelled(), exec("COMMIT") else { return nil }
        committed = true
        lastHistoryError = nil
        if count > 0 { historyDidChange = true }
        return (count, marks)
    }

    private func insertBookmarks(_ source: [BookmarkImportItem], cancelled: () -> Bool = { false }) -> BookmarkImportResult? {
        var seen = Set<String>()
        let rows = source.filter {
            ["http", "https"].contains($0.url.scheme?.lowercased() ?? "")
                && $0.url.host?.isEmpty == false
                && seen.insert($0.url.absoluteString).inserted
        }
        var existing = Set<String>()
        let urls = rows.map { $0.url.absoluteString }
        for chunk in urls.chunked(max: variableChunkSize()) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            guard run("SELECT url FROM bookmarks WHERE url IN (\(placeholders))", chunk, {
                existing.insert(self.text($0, 0))
            }) else { return nil }
        }
        let fresh = rows.filter { !existing.contains($0.url.absoluteString) }
        let fallbackDate = Date.now
        var folders: [String: BookmarkFolder] = [:]
        guard run("SELECT id, name, position FROM bookmark_folders ORDER BY position", [], { st in
            let folder = BookmarkFolder(id: self.text(st, 0), name: self.text(st, 1),
                                        position: Int(sqlite3_column_int64(st, 2)))
            folders[folder.name.lowercased()] = folder
        }) else { return nil }
        var imported = 0, made = 0
        var nextPosition = (folders.values.map(\.position).max() ?? -1) + 1
        for (index, item) in fresh.enumerated() {
            guard !cancelled() else { lastHistoryError = "Import cancelled."; return nil }
            let name = item.folder?.trimmingCharacters(in: .whitespacesAndNewlines)
            var folderID: String?
            if let name, !name.isEmpty {
                let key = name.lowercased()
                if let folder = folders[key] { folderID = folder.id }
                else {
                    let folder = BookmarkFolder(id: UUID().uuidString, name: name, position: nextPosition)
                    guard run("INSERT INTO bookmark_folders (id, name, position, created_at) VALUES (?, ?, ?, ?)",
                              [folder.id, folder.name, folder.position, Date.now.timeIntervalSince1970]) else { return nil }
                    nextPosition += 1
                    folders[key] = folder; folderID = folder.id; made += 1
                }
            }
            let folder: Any = folderID.map { (folderAliases[$0] ?? $0) as Any } ?? NSNull()
            let date = item.at ?? fallbackDate.addingTimeInterval(-Double(index))
            guard run("INSERT INTO bookmarks (url, title, at, folder_id) VALUES (?, ?, ?, ?)",
                      [item.url.absoluteString, item.title, date.timeIntervalSince1970, folder]),
                  sqlite3_changes(db) == 1 else { return nil }
            imported += 1
        }
        return BookmarkImportResult(imported: imported, folders: made)
    }
}

private extension Array {
    func chunked(max size: Int) -> [[Element]] {
        guard size > 0 else { return [] }
        var chunks: [[Element]] = []
        var start = 0
        while start < count {
            let end = Swift.min(start + size, count)
            chunks.append(Array(self[start..<end]))
            start = end
        }
        return chunks
    }
}
