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
        suspensionSweep = { SuspensionSweep.sweep(now: $0) }
        suspensionRelieve = { SuspensionSweep.relieve(critical: $0) }
        refreshAfterSleep = { SuspensionSweep.refreshAfterSleep() }
        suspendIfEligible = { await SuspensionSweep.suspendIfEligible($0, underPressure: $1, draftCheck: $2) }
    }
}
