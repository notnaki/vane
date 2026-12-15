import Foundation
import VaneCore

/// iCloud capture and apply for a profile's library live in VaneSync (`StoreICloud`), which
/// vane cannot import; `StorageHooks.install()` there fills these at launch. They run on
/// `Store`'s bulk-writer executor during background sync, never per frame, so the storage
/// is `nonisolated(unsafe)`: written once before launch, read afterwards. The defaults fail,
/// which `Store` already treats as a sync error.
package enum StorageHooks {
    nonisolated(unsafe) package static var prepareICloudIdentities: (_ db: StoreConnection, _ namespace: String) -> Bool = { _, _ in false }
    nonisolated(unsafe) package static var captureICloud: (_ db: StoreConnection, _ enabled: Set<ICloudCategory>, _ profile: UUID,
        _ namespace: String, _ identitiesOnly: Bool) throws -> [ICloudItem] = { _, _, _, _, _ in throw CocoaError(.fileReadUnknown) }
    nonisolated(unsafe) package static var applyICloudBody: (_ db: StoreConnection, _ item: ICloudItem, _ deleting: Bool,
        _ namespace: String) throws -> Void = { _, _, _, _ in throw CocoaError(.fileWriteUnknown) }
    /// A browser import's destination transaction, in VaneImport (`StoreImport`), filled by
    /// `ImportHooks.install()`. Runs on the bulk writer's executor during an import, never
    /// per frame. The default fails the import like a database error.
    nonisolated(unsafe) package static var importBrowserData: (_ db: StoreConnection, _ visits: [(url: URL, title: String, at: Date)],
        _ bookmarks: [BookmarkImportItem], _ cancelled: () -> Bool) -> (history: Int, bookmarks: BookmarkImportResult)? = { db, _, _, _ in
        db.lastHistoryError = "Imports are unavailable."
        return nil
    }
}
