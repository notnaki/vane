import AppKit
import UniformTypeIdentifiers
import vane
import VaneCore
import VanePasswords
import VaneTools

extension PasswordImport {
    // MARK: UI

    struct BatchOperations: Sendable {
        var existing: @Sendable (UUID) -> Set<String> = { Set(Passwords.all(profileID: $0).map(\.id)) }
        var save: @Sendable (Entry, UUID) -> Bool = {
            Passwords.save(origin: $0.origin, account: $0.account, password: $0.password,
                           profileID: $1, replacingExisting: false)
        }
    }

    /// Keep the whole batch ordered with credential edits/deletion. A profile retired
    /// during source parsing cannot be recreated by a later per-entry Keychain save.
    @MainActor static func importFileAsync(_ file: URL, profileID: UUID,
                                          operations: BatchOperations = BatchOperations()) async throws
        -> (imported: Int, skipped: Int, failed: Int) {
        try await ImportOperations.run { _ in
            let destination = Store.store(for: profileID)
            let cancellation = StoreImportCancellation()
            return try await withTaskCancellationHandler {
                try await Passwords.perform {
                    guard !destination.isRetired else { throw CancellationError() }
                    return try importFile(file, existing: operations.existing(profileID),
                                          checkCancellation: {
                        if cancellation.isCancelled { throw CancellationError() }
                    }, save: {
                        guard !destination.isRetired else { return false }
                        return operations.save($0, profileID)
                    })
                }
            } onCancel: { cancellation.cancel() }
        }
    }

    @MainActor static func chooseAndImport(profileID: UUID = ProfileManager.activeProfileID) {
        let panel = NSOpenPanel()
        panel.title = "Import Passwords"
        panel.message = "Choose a password export (.csv) from Chrome, Safari, Firefox, "
            + "Edge, Brave, 1Password or Bitwarden."
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let file = panel.url else { return }

        Task {
            let alert = StyledAlert()
            alert.symbol = "key"
            do {
                let result = try await importFileAsync(file, profileID: profileID)
                let imported = result.imported
                alert.messageText = result.failed == 0
                    ? "Imported \(imported) password\(imported == 1 ? "" : "s")."
                    : "Some passwords could not be imported."
                if result.failed > 0 { alert.alertStyle = .warning }
                alert.informativeText = (result.failed > 0
                    ? "\(imported) saved; \(result.failed) failed. Existing passwords were kept. Check Keychain access and try importing again.\n\n"
                    : "")
                    + (result.skipped > 0 ? "\(result.skipped) invalid, duplicate or existing row(s) were skipped. Existing passwords were kept.\n\n" : "")
                    + "That export file is plain text. Delete it when you no longer need it."
            } catch {
                alert.alertStyle = .warning
                alert.messageText = "Could not import that file."
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }
}

/// Netscape bookmark HTML from Vane or another browser. Folder names are retained; nested
/// paths are displayed as a single readable folder because the native manager is one level.
enum BookmarkImport {
    @discardableResult
    @MainActor package static func importFile(_ url: URL, profileID: UUID = ProfileManager.activeProfileID) throws
        -> BookmarkImportResult {
        let items = try readItems(url)
        guard let result = Store.store(for: profileID).importBookmarks(items) else {
            throw PasswordImport.Failure("the bookmarks could not be saved")
        }
        return result
    }

    static func readItems(_ url: URL) throws -> [BookmarkImportItem] {
        let entries = try Export.checkedNetscapeEntries(ImportWork.readText(url))
        guard !entries.isEmpty else { throw PasswordImport.Failure("no bookmarks were found") }
        let items = entries.compactMap { entry -> BookmarkImportItem? in
            guard let url = URL(page: entry.row.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.host?.isEmpty == false else { return nil }
            return BookmarkImportItem(url: url, title: entry.row.title,
                                      folder: entry.folder, at: entry.importedAt)
        }
        guard !items.isEmpty else { throw PasswordImport.Failure("no usable web bookmarks were found") }
        return items
    }

    @MainActor static func importFileAsync(_ url: URL, profileID: UUID) async throws -> BookmarkImportResult {
        try await ImportOperations.run { admission in
            let destination = Store.store(for: profileID)
            let items = try await ImportWork.run { try readItems(url) }
            try Task.checkCancellation()
            return try await destination.importBookmarksAsync(items, admission: admission)
        }
    }

    @MainActor static func chooseAndImport(profileID: UUID = ProfileManager.activeProfileID) {
        let panel = NSOpenPanel()
        panel.title = "Import Bookmarks"
        panel.message = "Choose a bookmark HTML export from Vane, Safari, Chrome, Firefox or Edge."
        panel.allowedContentTypes = [.html]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        Task {
            let alert = StyledAlert()
            alert.symbol = "bookmark"
            do {
                let result = try await importFileAsync(file, profileID: profileID)
                alert.messageText = "Imported \(result.imported) bookmark\(result.imported == 1 ? "" : "s")."
                alert.informativeText = result.folders == 0 ? "" : "Created \(result.folders) folder\(result.folders == 1 ? "" : "s")."
                rebuild()
                BookmarkManager.refresh(profileID: profileID)
            } catch {
                alert.alertStyle = .warning
                alert.messageText = "Could not import that bookmark file."
                alert.informativeText = error.localizedDescription
            }
            alert.runModal()
        }
    }
}
