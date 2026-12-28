import Foundation
import SQLite3
import VaneCore
import vane

/// Capturing a library's bookmarks and history as iCloud records, and applying incoming
/// ones, moved out of Sources/Vane/Store.swift. `Store` keeps the queueing, the transaction
/// around an apply and its own checks; it reaches these through `StorageHooks`, on its bulk
/// writer's executor. Background sync only, never per frame.
extension StorageHooks {
    /// Called by `installFeatures()` in Sources/VaneApp/Features.swift.
    package static func install() {
        prepareICloudIdentities = { $0.prepareICloudIdentities(namespace: $1) }
        captureICloud = { try $0.captureICloud($1, profile: $2, namespace: $3, identitiesOnly: $4) }
        applyICloudBody = { try $0.applyICloudBody($1, deleting: $2, namespace: $3) }
    }
}

extension StoreConnection {
    func iCloudTimestamp(_ row: OpaquePointer, _ column: Int32) throws -> Double {
        let value = sqlite3_column_double(row, column)
        guard [SQLITE_INTEGER, SQLITE_FLOAT].contains(sqlite3_column_type(row, column)), value.isFinite else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
    func prepareICloudIdentities(namespace: String) -> Bool {
        guard namespace.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        let aliasTable = "icloud_bookmark_aliases" + namespace
        guard exec("CREATE TABLE IF NOT EXISTS \(aliasTable)(alias TEXT PRIMARY KEY, canonical TEXT NOT NULL, deleted INTEGER NOT NULL DEFAULT 0)") else { return false }
        for table in ["bookmarks", "visits"] {
            var exists = false
            guard run("PRAGMA table_info(\(table))", [], { if self.text($0, 1) == "sync_id" { exists = true } }) else { return false }
            if !exists && !exec("ALTER TABLE \(table) ADD COLUMN sync_id TEXT") { return false }
            // Every incoming record looks itself up by identity: without this, each one reads
            // the whole table. Not unique, so a library that already holds a duplicate still syncs.
            guard exec("CREATE INDEX IF NOT EXISTS \(table)_sync_id ON \(table)(sync_id)") else { return false }
        }
        return true
    }

    func captureICloud(_ enabled: Set<ICloudCategory>, profile: UUID, namespace: String = "", identitiesOnly: Bool = false) throws -> [ICloudItem] {
        if !identitiesOnly { guard prepareICloudIdentities(namespace: namespace) else { throw CocoaError(.fileReadCorruptFile) } }
        var result: [ICloudItem] = []
        var serializationError: Error?
        guard transaction({
            for (category, table) in [(ICloudCategory.bookmarks, "bookmarks"), (.history, "visits")] where enabled.contains(category) {
                if identitiesOnly {
                    // A library that never synced has no identities to read.
                    var exists = false
                    guard self.run("PRAGMA table_info(\(table))", [], { if self.text($0, 1) == "sync_id" { exists = true } }) else { return false }
                    if !exists { continue }
                    guard self.run("SELECT sync_id FROM \(table) WHERE sync_id IS NOT NULL", [], { row in
                        result.append(ICloudItem(category: category, id: self.text(row, 0), profileID: profile, parentID: nil, fields: [:]))
                    }) else { return false }
                } else {
                    var missing: [Int64] = []
                    guard self.run("SELECT id FROM \(table) WHERE sync_id IS NULL", [], { missing.append(sqlite3_column_int64($0, 0)) }) else { return false }
                    for row in missing {
                        guard self.run("UPDATE \(table) SET sync_id = ? WHERE id = ?", [UUID().uuidString, row]) else { return false }
                    }
                    let folder = category == .bookmarks ? "folder_id" : "NULL"
                    guard self.run("SELECT sync_id,url,title,at,\(folder) FROM \(table)", [], { row in
                        // Too long to sync: neither sent nor taken for deleted.
                        if category == .history, sqlite3_column_bytes(row, 1) > URL.longestKept {
                            return result.append(.unsyncable(category: .history, id: self.text(row, 0), profileID: profile))
                        }
                        do {
                            let fields: [String: Any] = ["url": Self.address(self.text(row, 1), of: self.text(row, 0)), "title": self.text(row, 2), "at": try self.iCloudTimestamp(row, 3), "kind": "page", "folderID": sqlite3_column_type(row, 4) == SQLITE_NULL ? NSNull() : self.text(row, 4)]
                            let encoded = try fields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed, .sortedKeys]) }
                            result.append(ICloudItem(category: category, id: self.text(row, 0), profileID: profile, parentID: nil, fields: encoded))
                        } catch { serializationError = error }
                    }), serializationError == nil else { return false }
                }
                if category == .bookmarks {
                    guard self.run("SELECT id,name,position FROM bookmark_folders", [], { row in
                        let fields: [String: Any] = ["name": self.text(row, 1), "position": Int(sqlite3_column_int64(row, 2)), "kind": "folder"]
                        do {
                            let encoded = try fields.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
                            result.append(ICloudItem(category: .bookmarks, id: "folder:" + self.text(row, 0), profileID: profile, parentID: nil, fields: encoded))
                        } catch { serializationError = error }
                    }), serializationError == nil else { return false }
                }
            }
            return true
        }) else { throw serializationError ?? CocoaError(.fileWriteUnknown) }
        return result
    }

    /// A bookmark's address, also while it stands aside for another that takes it.
    private static func address(_ stored: String, of id: String) -> String {
        stored.hasSuffix(" " + id) ? String(stored.dropLast(id.count + 1)) : stored
    }

    func applyICloudBody(_ source: ICloudItem, deleting: Bool, namespace: String) throws {
        var item = source
        let aliasTable = "icloud_bookmark_aliases" + namespace
        guard prepareICloudIdentities(namespace: namespace) else { throw CocoaError(.fileWriteUnknown) }
        if item.category == .bookmarks, !item.id.hasPrefix("folder:") {
            var canonical: String?, retired = false
            guard run("SELECT canonical,deleted FROM \(aliasTable) WHERE alias = ?", [item.id], { row in
                canonical = self.text(row, 0); retired = sqlite3_column_int64(row, 1) != 0
            }) else { throw CocoaError(.fileReadCorruptFile) }
            if retired && !deleting {
                // In a sync the journal knows: one deleted and still live was brought back, by a
                // backup restored elsewhere or as the page's new bookmark there.
                guard ICloudApplyContext.baselineIsComplete else { return }
                guard run("DELETE FROM \(aliasTable) WHERE alias=?", [item.id]) else { throw CocoaError(.fileWriteUnknown) }
                canonical = nil
            }
            if let canonical, deleting, canonical != item.id {
                // A journal retires losing duplicate identities separately. Their
                // tombstones must never delete the deterministic surviving bookmark.
                guard run("UPDATE \(aliasTable) SET deleted=1 WHERE alias=?", [item.id]) else { throw CocoaError(.fileWriteUnknown) }
                return
            }
            if let canonical, !ICloudApplyContext.deletedIDs.contains(canonical) { item.id = canonical }
        }
        if !deleting, !item.id.hasPrefix("folder:") {
            let table = item.category == .bookmarks ? "bookmarks" : "visits"
            let folder = item.category == .bookmarks ? "folder_id" : "NULL"
            var previous: [String: Data] = [:]
            var serializationError: Error?
            guard run("SELECT url,title,at,\(folder) FROM \(table) WHERE sync_id = ?", [item.id], { row in
                do {
                    let object: [String: Any] = ["url": Self.address(self.text(row, 0), of: item.id), "title": self.text(row, 1), "at": try self.iCloudTimestamp(row, 2), "folderID": sqlite3_column_type(row, 3) == SQLITE_NULL ? NSNull() : self.text(row, 3)]
                    previous = try object.mapValues { try JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) }
                } catch { serializationError = error }
            }) else { throw CocoaError(.fileReadCorruptFile) }
            if let serializationError { throw serializationError }
            if previous.isEmpty, ICloudApplyContext.baseline[source.key] != nil { return }
            let patch = ICloudApplyContext.reconcile(source, current: previous)
            item.fields = previous.merging(patch.fields) { _, incoming in incoming }
        }
        func value<T: Decodable>(_ key: String, _ type: T.Type) throws -> T {
            guard let bytes = item.fields[key] else { throw CocoaError(.fileReadCorruptFile) }
            return try JSONDecoder().decode(type, from: bytes)
        }
        if item.id.hasPrefix("folder:") {
            let id = String(item.id.dropFirst(7))
            let ok: Bool
            if deleting {
                if let ownedID = folderAliases[id], ownedID != id {
                    // The identity that lost a same-name merge retires; the folder stays.
                    folderAliases[id] = nil
                    ok = true
                } else {
                    ok = run("UPDATE bookmarks SET folder_id = NULL WHERE folder_id = ?", [id])
                        && run("DELETE FROM bookmark_folders WHERE id = ?", [id])
                }
            } else {
                var current: [String: Data] = [:]
                var serializationError: Error?
                guard run("SELECT name,position FROM bookmark_folders WHERE id = ?", [folderAliases[id] ?? id], { row in
                    do {
                        current = ["name": try JSONEncoder().encode(self.text(row, 0)), "position": try JSONEncoder().encode(Int(sqlite3_column_int64(row, 1))), "kind": try JSONEncoder().encode("folder")]
                    } catch { serializationError = error }
                }) else { throw CocoaError(.fileReadCorruptFile) }
                if let serializationError { throw serializationError }
                if current.isEmpty, ICloudApplyContext.baseline[source.key] != nil { return }
                item.fields = current.merging(ICloudApplyContext.reconcile(source, current: current).fields) { _, incoming in incoming }
                let name = try value("name", String.self)
                let position = try value("position", Int.self)
                // Deleted elsewhere, and another made with or given its name: the old one steps aside
                // until this apply deletes it. As one, the new folder would go with it, and every
                // bookmark in it be unfiled on every Mac.
                var namesake: String?
                guard run("SELECT id FROM bookmark_folders WHERE name = ? COLLATE NOCASE AND id <> ?", [name, id], { namesake = self.text($0, 0) }) else { throw CocoaError(.fileReadCorruptFile) }
                if let namesake, ICloudApplyContext.deletedIDs.contains("folder:" + namesake) {
                    guard run("UPDATE bookmark_folders SET name = name || ' ' || id WHERE id = ?", [namesake]) else { throw CocoaError(.fileWriteUnknown) }
                    folderAliases[id] = nil
                }
                // Existing same-name folders retain the deterministic surviving identity.
                ok = run("INSERT INTO bookmark_folders(id,name,position,created_at) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,position=excluded.position", [id, name, position, Date.now.timeIntervalSince1970])
                    || mergeICloudBookmarkFolder(named: name, id: id)
            }
            guard ok else { throw CocoaError(.fileWriteUnknown) }; return
        }
        let table = item.category == .bookmarks ? "bookmarks" : "visits"
        if deleting {
            let removed: Bool = {
                if item.category == .bookmarks {
                    guard self.run("INSERT INTO \(aliasTable)(alias,canonical,deleted) VALUES(?,?,1) ON CONFLICT(alias) DO UPDATE SET deleted=1", [item.id,item.id]),
                          self.run("UPDATE \(aliasTable) SET deleted=1 WHERE canonical = ?", [item.id]) else { return false }
                }
                return self.run("DELETE FROM \(table) WHERE sync_id = ?", [item.id])
            }()
            guard removed else { throw CocoaError(.fileWriteUnknown) }
            if item.category == .history { historyDidChange = true }
            return
        }
        let url = try value("url", String.self), title = try value("title", String.self), at = try value("at", Double.self)
        guard let parsed = URL(string: url), ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), at.isFinite else { throw CocoaError(.fileReadCorruptFile) }
        let folder = try item.fields["folderID"].flatMap { try JSONDecoder().decode(String?.self, from: $0) }
        let written: Bool = {
            if item.category == .bookmarks {
                var collision: String?
                guard self.run("SELECT sync_id FROM bookmarks WHERE url = ?", [url], { collision = self.text($0, 0) }) else { return false }
                if let old = collision, old != item.id, ICloudApplyContext.deletedIDs.contains(old) {
                    // Deleted elsewhere and bookmarked again: not a duplicate, which would go with it.
                    guard self.run("DELETE FROM bookmarks WHERE sync_id = ?", [old]) else { return false }
                    collision = nil
                }
                if let old = collision, old != item.id, let next = ICloudApplyContext.movedBookmarks[old], next != url {
                    // It moves on in this same apply: until its turn it stands aside, see `address`.
                    guard self.run("UPDATE bookmarks SET url = url || ' ' || sync_id WHERE sync_id = ?", [old]) else { return false }
                    collision = nil
                }
                if let collision, !collision.isEmpty {
                    let surviving = min(collision, item.id)
                    for alias in Set([collision, item.id, source.id]) {
                        guard self.run("INSERT INTO \(aliasTable)(alias,canonical,deleted) VALUES(?,?,0) ON CONFLICT(alias) DO UPDATE SET canonical=excluded.canonical", [alias,surviving]) else { return false }
                    }
                    guard self.run("UPDATE \(aliasTable) SET canonical=? WHERE canonical IN (?,?)", [surviving,collision,item.id]) else { return false }
                    // Its address was changed elsewhere to one that is bookmarked here: the row with
                    // the old address goes, or two rows have one identity and no sync works again.
                    return self.run("DELETE FROM bookmarks WHERE sync_id=? AND url<>?", [item.id, url])
                        && self.run("UPDATE bookmarks SET title=?,at=?,folder_id=?,sync_id=? WHERE url=?", [title, at, folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(), surviving, url])
                }
            }
            var rowID: Int64?
            guard self.run("SELECT id FROM \(table) WHERE sync_id = ?", [item.id], { rowID = sqlite3_column_int64($0, 0) }) else { return false }
            if let rowID {
                if item.category == .bookmarks { return self.run("UPDATE bookmarks SET url=?,title=?,at=?,folder_id=? WHERE id=?", [url,title,at,folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(),rowID]) }
                return self.run("UPDATE visits SET url=?,title=?,at=? WHERE id=?", [url,title,at,rowID])
            }
            if item.category == .bookmarks { return self.run("INSERT INTO bookmarks(url,title,at,folder_id,sync_id) VALUES(?,?,?,?,?)", [url,title,at,folder.map { (self.folderAliases[$0] ?? $0) as Any } ?? NSNull(),item.id]) }
            // The same visit under another identity, as when a backup restore brought back
            // a visit that had no identity yet and capture gave it a new one: one row, and
            // every Mac settles on the lower identity. The journal retires the other
            // (`ICloudJournal.markApplied`), so no visit shows twice anywhere.
            var twin: (row: Int64, id: String?)?
            guard self.run("SELECT id,sync_id FROM visits WHERE url = ? AND at = ? ORDER BY id LIMIT 1", [url, at], { row in
                twin = (sqlite3_column_int64(row, 0), sqlite3_column_type(row, 1) == SQLITE_NULL ? nil : self.text(row, 1))
            }) else { return false }
            if let twin {
                guard twin.id.map({ item.id < $0 }) ?? true else { return true }
                return self.run("UPDATE visits SET sync_id=? WHERE id=?", [item.id, twin.row])
            }
            return self.run("INSERT INTO visits(url,title,at,sync_id) VALUES(?,?,?,?)", [url,title,at,item.id])
        }()
        guard written else { throw CocoaError(.fileWriteUnknown) }
        if item.category == .history { historyDidChange = true }
    }
}
