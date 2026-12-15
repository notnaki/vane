import AppKit
import SwiftUI

/// Search, organize and edit the active profile's bookmarks in one native window.
@MainActor package enum BookmarkManager {
    package enum KeyCommand: Equatable { case previous, next, open }

    package nonisolated static func actionProfile(window: UUID?, active: UUID) -> UUID {
        window ?? active
    }

    package static var currentActionProfile: UUID {
        actionProfile(window: Windows.current?.profileID, active: ProfileManager.activeProfileID)
    }

    package static func browserWindow(for profileID: UUID) -> TabStore? {
        if profileID == Profile.incognito.id {
            return Windows.current(in: profileID, isPrivate: true) ?? Windows.open(isPrivate: true)
        }
        return Windows.current(in: profileID)
            ?? ProfileManager.shared.profiles.first(where: { $0.id == profileID }).map {
                Windows.open(profile: $0)
            }
    }

    package nonisolated static func keyboardSelection(ids: [Int64], selected: Set<Int64>,
                                               step: Int) -> Set<Int64> {
        guard !ids.isEmpty else { return [] }
        guard let selectedID = ids.first(where: selected.contains),
              let index = ids.firstIndex(of: selectedID) else { return [step < 0 ? ids.last! : ids.first!] }
        return [ids[min(max(index + step, 0), ids.count - 1)]]
    }

    package nonisolated static func keyCommand(for key: KeyEquivalent,
                                        _ modifiers: EventModifiers) -> KeyCommand? {
        guard modifiers.isEmpty else { return nil }
        if key == .upArrow { return .previous }
        if key == .downArrow { return .next }
        if key == .return { return .open }
        return nil
    }

    /// The window lives in VaneWindows.
    package static func show(profileID requested: UUID = ProfileManager.activeProfileID) {
        WindowsHooks.showBookmarks(requested)
    }

    package static func refresh(profileID requested: UUID) {
        WindowsHooks.refreshBookmarks(requested)
    }

    /// Store-level checks use an isolated database and exercise the same APIs the window
    /// calls. Kept here so the manager feature owns its fixture without widening Store.
    package static func check() -> [(String, Bool)] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("vane-bookmarks-" + UUID().uuidString)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Store(path: directory.appendingPathComponent("bookmarks.db").path)
        let first = URL(string: "https://example.test/100%25")!
        let second = URL(string: "https://swift.test")!
        var out: [(String, Bool)] = []
        func expect(_ name: String, _ condition: Bool) { out.append((name, condition)) }
        let profileA = UUID(), profileB = UUID()
        expect("bookmark actions prefer the focused window's profile",
               actionProfile(window: profileB, active: profileA) == profileB)
        expect("bookmark actions fall back to the active profile without a browser window",
               actionProfile(window: nil, active: profileA) == profileA)
        expect("bookmark fixture imports pages", store.addBookmarks([(first, "A 100% Guide"), (second, "Swift")]) == 2)
        let duplicateImport = store.importBookmarks([
            BookmarkImportItem(url: first, title: "First source title", folder: "First"),
            BookmarkImportItem(url: first, title: "Later source title", folder: "Later")
        ])
        expect("a valid import with only existing urls reports zero new rather than failure",
               duplicateImport == BookmarkImportResult(imported: 0, folders: 0))
        let fresh = Store(path: directory.appendingPathComponent("import.db").path)
        let ordered = fresh.importBookmarks([
            BookmarkImportItem(url: first, title: "First source title", folder: "First", at: Date(timeIntervalSince1970: 20)),
            BookmarkImportItem(url: first, title: "Later source title", folder: "Later", at: Date(timeIntervalSince1970: 30))
        ])
        expect("the first duplicate in source order owns title and folder",
               ordered == BookmarkImportResult(imported: 1, folders: 1)
               && fresh.managedBookmarks().first?.title == "First source title"
               && fresh.managedBookmarks().first?.at == Date(timeIntervalSince1970: 20)
               && fresh.bookmarkFolders().map(\.name) == ["First"])
        let bulk = Store(path: directory.appendingPathComponent("bulk.db").path)
        let many = (0..<1_005).map { (URL(string: "https://bulk.test/\($0)")!, "Page \($0)") }
        _ = bulk.addBookmarks(many)
        let manyIDs = Set(bulk.managedBookmarks(limit: 2_000).map(\.id))
        let bulkFolder = bulk.createBookmarkFolder(named: "Bulk")
        expect("bulk operations chunk beyond the conservative SQLite bind ceiling",
               manyIDs.count == 1_005
               && bulkFolder.map { bulk.moveBookmarks(manyIDs, to: $0.id) } == true
               && bulk.deleteBookmarks(manyIDs) && bulk.managedBookmarks().isEmpty)
        let folder = store.createBookmarkFolder(named: "  Reading  ")
        expect("folder names are trimmed", folder?.name == "Reading")
        let ids = Set(store.managedBookmarks().map(\.id))
        expect("bulk move puts every selected page in a folder",
               folder.map { store.moveBookmarks(ids, to: $0.id) && store.managedBookmarks(folderID: $0.id).count == 2 } == true)
        expect("search treats percent as text", store.managedBookmarks(matching: "%").count == 1)
        let accented = Store(path: directory.appendingPathComponent("accents.db").path)
        _ = accented.addBookmarks([(URL(string: "https://cafe.test/menu")!, "Café Menu"),
                                   (URL(string: "https://plain.test")!, "Cafe Plain")])
        expect("search folds accents both ways, like the command bar's",
               accented.managedBookmarks(matching: "cafe me").map(\.title) == ["Café Menu"]
               && accented.managedBookmarks(matching: "CAFÉ").count == 2
               && accented.managedBookmarks(matching: "cafe", limit: 1).count == 1)
        if let mark = store.managedBookmarks().first {
            expect("editing cannot collide with another bookmark url",
                   !store.updateBookmark(mark.id, url: mark.url == first.absoluteString ? second : first,
                                         title: mark.title, folderID: mark.folderID))
        }
        if let folder {
            expect("deleting a folder leaves its bookmarks unfiled",
                   store.deleteBookmarkFolder(folder.id) && store.managedBookmarks(unfiledOnly: true).count == 2)
        }
        expect("bulk delete removes every selected bookmark",
               store.deleteBookmarks(ids) && store.managedBookmarks().isEmpty)
        let dated = Export.Row(url: first.absoluteString, title: "Guide", at: Date(timeIntervalSince1970: 10))
        let html = Export.bookmarksHTML([Export.BookmarkEntry(row: dated, folder: "Reading")])
        let parsed = Export.parseNetscapeEntries(html)
        expect("bookmark export round-trips folder names",
               parsed.count == 1 && parsed.first?.folder == "Reading" && parsed.first?.row == dated)
        let compact = "<DL><p><DT><H3>Work</H3><DL><p><DT><A HREF=\"https://compact.test\">Compact</A></DL><p></DL><p>"
        let compactParsed = Export.parseNetscapeEntries(compact)
        expect("folder import does not depend on line breaks",
               compactParsed.count == 1 && compactParsed.first?.folder == "Work")
        let chronological = [
            Export.BookmarkEntry(row: .init(url: "https://new.test", title: "New", at: Date(timeIntervalSince1970: 30)), folder: "Work"),
            Export.BookmarkEntry(row: .init(url: "https://old.test", title: "Old", at: Date(timeIntervalSince1970: 10)), folder: "Work")
        ]
        let roundTrip = Export.parseNetscapeEntries(Export.bookmarksHTML(chronological))
        let datedImport = Store(path: directory.appendingPathComponent("dated.db").path)
        let importedRoundTrip = datedImport.importBookmarks(roundTrip.compactMap { entry in
            URL(string: entry.row.url).map {
                BookmarkImportItem(url: $0, title: entry.row.title,
                                   folder: entry.folder, at: entry.importedAt)
            }
        })
        expect("bookmark export and import preserve row order and ADD_DATE",
               importedRoundTrip?.imported == 2
               && datedImport.managedBookmarks().map(\.url) == chronological.map(\.row.url)
               && datedImport.managedBookmarks().map(\.at) == chronological.map(\.row.at))
        let undated = Store(path: directory.appendingPathComponent("undated.db").path)
        _ = undated.importBookmarks([
            BookmarkImportItem(url: URL(string: "https://first-undated.test")!, title: "First", folder: nil),
            BookmarkImportItem(url: URL(string: "https://second-undated.test")!, title: "Second", folder: nil)
        ])
        expect("bookmarks without ADD_DATE keep deterministic source order",
               undated.managedBookmarks().map(\.title) == ["First", "Second"])
        expect("keyboard arrows choose adjacent rows and Return opens the chosen row",
               keyboardSelection(ids: [1, 2, 3], selected: [], step: 1) == [1]
               && keyboardSelection(ids: [1, 2, 3], selected: [1], step: 1) == [2]
               && keyboardSelection(ids: [1, 2, 3], selected: [2], step: -1) == [1]
               && keyCommand(for: .return, []) == .open
               && keyCommand(for: .return, .command) == nil)
        return out
    }
}
