import Foundation
import WebKit
import vane

/// The launch sweep of website data stores no profile owns, moved out of
/// Sources/Vane/Profiles.swift. `ProfileManager.init` schedules it on the main actor, as
/// before, and reaches it through `ProfilesHooks`. Once per launch, never per frame.
extension ProfileManager {
    /// Run at launch. Picks up the store that `eraseWebsiteData` emptied but could not
    /// unregister, and anything left behind by a crash mid-delete.
    /// ponytail: fire-and-forget. Worst case it fails again and next launch tries again —
    /// the data inside is already gone either way, so there is nothing to report to anyone.
    static func sweepOrphanedDataStores(keeping live: [UUID]) {
        guard maySweepDataStores(dataDirectory: Store.overrideDirectory) else { return }
        registeredDataStores { registered in
            let orphans = orphanedStores(registered, keeping: live)
            guard !orphans.isEmpty else { return }
            Task { @MainActor in
                for id in orphans where dataStores[id] == nil {
                    WKWebsiteDataStore.remove(forIdentifier: id) { _ in }
                }
            }
        }
    }
}
