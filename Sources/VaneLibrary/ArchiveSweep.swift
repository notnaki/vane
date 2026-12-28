import Foundation
import vane
import VaneCore

// MARK: - Auto Archive

/// The auto-archive sweep's per-window pass, off `Suspension`'s once-a-minute timer via
/// `Archive.sweep` and `LibraryHooks.archiveIdleToday`. The removal itself, with its
/// animation, stays in vane (`finishArchivingToday`).
extension TabStore {
    /// Capture one sweep's eligibility and Space ownership before removing anything.
    /// A peer's selection must never wake the next page the sweep intends to retire.
    /// `cleared`: a page already asked, with nothing unsaved.
    package func archiveIdleToday(now: Date, after: TimeInterval, cleared: Tab.ID? = nil) {
        SharedTabs.flush()
        let shapes = [pins, todayShape] + stashes.values.flatMap { [$0.pins, $0.todayShape] }
        var owned = Set<String>(), blocked = Set<String>()
        for shape in shapes {
            // A locked folder's tabs stay in it, open or not: their clocks ran while it was locked,
            // so opening it would empty it into the Library.
            let locked = Pins.TraversalIndex(shape.entries).lockedRows(in: shape.entries, unlocked: [])
            // Match lockedFolders(for:): the first owning shape decides protection.
            let rows = Set(shape.entries.map(\.id))
            blocked.formUnion(locked.subtracting(owned))
            owned.formUnion(rows)
        }
        var stashedSpaces: [Tab.ID: UUID] = [:]
        for (space, stash) in stashes {
            for tab in stash.tabs where stashedSpaces[tab.id] == nil { stashedSpaces[tab.id] = space }
        }
        // Any pane of any window, not only this window's focused one.
        let shown = Suspension.Membership(stores: TabStore.all)
        var seen = Set<Tab.ID>()
        let doomed = everyTab.compactMap { tab -> (tab: Tab, stashed: UUID?)? in
            let fullScreen: Bool = tab.existingWeb.map { $0.fullscreenState != .notInFullscreen } ?? false
            guard seen.insert(tab.id).inserted, !blocked.contains(tab.id.uuidString),
                  Archive.due(kind: tab.kind,
                    idle: Archive.idle(now: now, lastActive: tab.lastActive, lastQuiet: max(tab.lastQuiet, tab.lastMutedQuiet)),
                    // Only an address an archive entry can hold: a file:// or custom-scheme
                    // tab would go with no entry and no undo (`finishArchivingToday`).
                    after: after, active: tab.id == current || shown.isActive(tab), loaded: TabAddress.restorable(tab.currentURL),
                    playing: tab.inMeetCall || tab.capturing || TabShares.shared.busy(tab.id)
                        || DocumentPictureInPicture.isOpen(from: tab) || TabAudio.isPlaying(tab)
                        || DevicesHooks.inUse(tab.id) || fullScreen) else { return nil }
            return (tab, stashedSpaces[tab.id])
        }
        // A page that would ask before it is closed stays: nobody is here to answer.
        _ = finishArchivingToday(doomed.filter { item in
            if let cleared { return item.tab.id == cleared }   // the others hear for themselves
            // It said so already, and nobody has used it since: not asked again every minute.
            if let objected = item.tab.objectedAt, objected > item.tab.lastActive { return false }
            return item.tab.canLeave { [weak self] objects in
                if !objects, item.tab.leaveHeard { self?.archiveIdleToday(now: now, after: after, cleared: item.tab.id) }
            }
        })
    }
}
