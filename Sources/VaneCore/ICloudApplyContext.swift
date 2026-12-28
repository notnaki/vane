import Foundation

/// Sync admission is separate from ordinary local-edit ownership. A cancelled
/// UI task must still preserve local writes, while a revoked cloud lease cannot
/// start a queued remote mutation after its category/account changes.
public final class ICloudAdmission: @unchecked Sendable {
    private let lock = NSLock()
    private var valid = true
    public init() {}
    public func revoke() { lock.withLock { valid = false } }
    public func check() throws { if !lock.withLock({ valid }) { throw CancellationError() } }
}

public enum ICloudApplyContext {
    @TaskLocal public static var admission: ICloudAdmission?
    @TaskLocal public static var baseline: [String: ICloudItem] = [:]
    /// True when `baseline` is a complete capture of the applied categories, taken just
    /// before apply: an entity absent from it is absent locally too.
    @TaskLocal public static var baselineIsComplete = false
    /// The ids this same apply deletes, after it has written what is live. A bookmark or folder
    /// made again elsewhere must not take the identity of the one it replaces.
    @TaskLocal public static var deletedIDs: Set<String> = []
    /// The bookmarks this same apply gives another address, and which: one that has not had its turn
    /// yet is no duplicate of the bookmark that takes the address it still holds.
    @TaskLocal public static var movedBookmarks: [String: String] = [:]
    /// Capture reads identities and writes nothing: no save first, no layout or sync
    /// identity given to what lacks one, no other Mac's rows, no network. Fields may come
    /// back empty; only `ICloudItem.key` counts. For the read of a just-restored library
    /// (`ICloudController.recordRestoredLibrary`).
    @TaskLocal public static var identitiesOnly = false

    public static func check() throws { try Task.checkCancellation(); try admission?.check() }

    /// One item this device cannot use is no reason to stop the rest of a sync. Rethrows the
    /// errors that are about the sync itself.
    public static func skip(_ item: String, _ error: any Error) throws {
        try check()
        switch error {
        case is CancellationError, ICloudFailure.storage, ICloudFailure.accountChanged: throw error
        default: NSLog("[vane] iCloud sync leaves %@ as it is here: %@", item, error.localizedDescription)
        }
    }

    /// The returned patch omits fields edited locally after the last capture.
    /// Owners call this inside their own serialization boundary, then merge it
    /// into the current native value. Deletion remains an explicit operation.
    public static func reconcile(_ incoming: ICloudItem, current: [String: Data]) -> ICloudItem {
        guard let expected = baseline[incoming.key] else { return incoming }
        var patch = incoming
        patch.fields = patch.fields.filter { key, _ in current[key] == expected.fields[key] }
        return patch
    }
}
