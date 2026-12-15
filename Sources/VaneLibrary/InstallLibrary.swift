import Foundation
import vane

extension LibraryHooks {
    /// Called by `installFeatures()` at launch and by the test bundle.
    package static func install() {
        moveAsync = { url, source, target, pinned, profile, occurrence in
            await LibraryMoves.moveAsync(url, from: source, to: target, pinned: pinned,
                                         profile: profile, occurrence: occurrence)
        }
        archiveIdleToday = { store, now, after in store.archiveIdleToday(now: now, after: after) }
    }
}
