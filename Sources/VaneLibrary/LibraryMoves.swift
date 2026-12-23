import AppKit
import vane
import VaneCore

// MARK: - Moving a page between Spaces

/// The cold half of the Library's Space cards: writing a page from one Space into another.
/// Runs on a drop or the Move to Space menu, never while the Library animates.
extension Library {
    static func commit(_ removal: Removal, kind: TabKind) -> Bool {
        guard ProfileManager.shared.updateSpace(removal.space) else { return false }
        if removal.space.layout == nil, let shape = removal.shape,
           let data = try? JSONEncoder().encode(shape) {
            UserDefaults.vane.set(data, forKey: TabStore.shapeKey(kind, space: removal.space.id,
                                                               profileID: removal.space.profileID))
        }
        return true
    }

    package static func move(_ url: URL, from source: UUID, to target: UUID,
                     pinned: Bool, profile: UUID, occurrence: LibraryOccurrence? = nil) {
        guard canMove(from: source, to: target, profile: profile) else { return }
        let kind: TabKind = pinned ? .pinned : .today
        let into = owner(of: target)
        // What the target opens. The card names a row by the page it is on, and a pinned row
        // browsed away from its home travels as its home — the same page `Spaces.move`
        // writes down — or the target window's strip would put the wander back on disk.
        var opens = url

        if let live = owner(of: source) {
            guard let tab = liveTab(url, kind: kind, occurrence: occurrence, in: live) else { return }
            // The source is on screen: hand the live tab to the code that already moves one,
            // which carries its scroll position and back/forward list across. That also
            // writes the target's list — harmless when the target is on screen too, because
            // that window rewrites the same list from its strip when it saves.
            opens = tab.pinnedURL ?? url
            Spaces.move(tab.id, to: target, as: kind, from: live)
        } else {
            let spaces = ProfileManager.shared.spaces(for: profile)
            guard let from = spaces.first(where: { $0.id == source }),
                  let removal = removing(url, kind: kind, from: from, occurrence: occurrence),
                  commit(removal, kind: kind) else { return }
            // The row leaves the source's sidecar with the page; what crosses into the
            // target is stripped down to its title — see below.
            var parked = Suspension.SpaceState.load(space: source, profileID: profile,
                                                    in: Store.directory)
            let carried = parked[url.absoluteString]
            if !(removal.space.tabURLs + (removal.space.pinnedTabURLs ?? [])).contains(url) {
                parked.removeValue(forKey: url.absoluteString)
            }
            Suspension.SpaceState.save(parked, space: source, profileID: profile,
                                       in: Store.directory)
            if into == nil, var to = spaces.first(where: { $0.id == target }) {
                switch kind {
                case .pinned: to.pinnedTabURLs = Spaces.appending(url, to: to.pinnedTabURLs ?? [])
                default:      to.tabURLs = Spaces.appending(url, to: to.tabURLs)
                }
                ProfileManager.shared.updateSpace(to)
                if let carried = carried.map({ Parked(title: $0.title) }) {
                    var landing = Suspension.SpaceState.load(space: target, profileID: profile,
                                                             in: Store.directory)
                    // Title only — no wander, no state — which is `Spaces.move`'s rule for
                    // the same handover: the target's list names the row at home, and state
                    // that wakes on another page would say otherwise.
                    landing[url.absoluteString] = carried
                    Suspension.SpaceState.save(landing, space: target, profileID: profile,
                                               in: Store.directory)
                }
            }
        }
        // The target is on screen: that window's strip is the truth, so the page has to open
        // there rather than only landing in a file the window is about to overwrite.
        if let into {
            let opened = into.newTabFromApp(opens)
            if pinned, let id = opened?.id { into.move(id, to: .pinned) }
        }
        // Every window of the profile draws these columns, and `spaces` is a file read.
        for store in TabStore.all where store.profileID == profile { store.spacesChanged() }
    }
}

@MainActor enum LibraryMoves {
    /// UI transfers persist the destination before removing the source row. The synchronous
    /// counterpart (`Library.move`) remains available to offline layout checks.
    static func moveAsync(_ url: URL, from source: UUID, to target: UUID,
                          pinned: Bool, profile: UUID, occurrence: LibraryOccurrence? = nil) async -> Bool {
        // One at a time per profile: a second drag waits for the first rather than being dropped.
        while Library.movingProfiles.contains(profile) { await Library.waitForMoves() }
        guard !AppLifecycle.shared.persistenceExitInProgress,
              Library.canMove(from: source, to: target, profile: profile),
              Library.movingProfiles.insert(profile).inserted else { return false }
        defer { Library.endMove(profile) }
        let kind: TabKind = pinned ? .pinned : .today
        if let live = Library.owner(of: source) {
            guard let tab = Library.liveTab(url, kind: kind, occurrence: occurrence, in: live) else { return false }
            await Spaces.moveAsync(tab.id, to: target, as: kind, from: live)
            return !live.tabs.contains { $0 === tab }
        }
        // As in `Spaces.moveTab`: the live Space behind a window is newer than its saved list.
        for owner in TabStore.all where !owner.isPrivate { _ = await owner.saveStashedSpaceAsync(target) }
        await Suspension.SpaceState.prepare(profiles: [profile], in: Store.directory)
        let manager = ProfileManager.shared
        let original = manager.spaces(for: profile)
        guard let from = original.first(where: { $0.id == source }),
              var to = original.first(where: { $0.id == target }),
              Library.removing(url, kind: kind, from: from, occurrence: occurrence) != nil else { return false }
        var parked = Suspension.SpaceState.load(space: source, profileID: profile, in: Store.directory)
        let carried = parked[url.absoluteString]
        let into = Library.owner(of: target)
        if let into {
            let opened = into.newTabFromApp(url)
            if pinned, let id = opened?.id { into.move(id, to: .pinned) }
            guard into.saveCurrentSpace(), await SessionPersistence.shared.flush() else {
                Toasts.show("Couldn’t save Space", kind: .error, in: into); return false
            }
        } else {
            let previousLanding = Suspension.SpaceState.load(space: target, profileID: profile, in: Store.directory)
            var landing = previousLanding
            if let carried { landing[url.absoluteString] = Parked(title: carried.title) }
            guard await Suspension.SpaceState.saveAsync(landing, space: target, profileID: profile, in: Store.directory) else {
                Toasts.show("Couldn’t save Space", kind: .error); return false
            }
            // A live owner or another metadata edit supersedes this captured transfer.
            guard manager.spaces(for: profile) == original, Library.owner(of: target) == nil, Library.owner(of: source) == nil else {
                // Keep any newer sidecar publication. A title-only orphan row is safe;
                // rolling back a captured document could overwrite a newer live edit.
                Toasts.show("Space changed mid-move", kind: .error, detail: "Try again."); return false
            }
            switch kind {
            case .pinned: to.pinnedTabURLs = Spaces.appending(url, to: to.pinnedTabURLs ?? [])
            default: to.tabURLs = Spaces.appending(url, to: to.tabURLs)
            }
            guard manager.updateSpace(to) else { return false }
        }
        // The destination is durable. Re-resolve the source before removing anything,
        // keeping a concurrently edited or newly opened source intact.
        guard Library.owner(of: source) == nil,
              manager.spaces(for: profile).first(where: { $0.id == source }) == from else {
            Toasts.show("Space changed mid-move", kind: .error, detail: "Its original tab was kept."); return false
        }
        // Protection can change independently of Space metadata during either await.
        guard let removal = Library.removing(url, kind: kind, from: from, occurrence: occurrence),
              Library.commit(removal, kind: kind) else { return false }
        if !(removal.space.tabURLs + (removal.space.pinnedTabURLs ?? [])).contains(url) {
            parked.removeValue(forKey: url.absoluteString)
        }
        if !(await Suspension.SpaceState.saveAsync(parked, space: source, profileID: profile, in: Store.directory)) {
            Toasts.show("Tab moved", kind: .error, detail: "Its old saved state couldn’t be removed.")
        }
        for id in [source, target] { await Session.forgetIfClosed(space: id, in: profile) }
        for store in TabStore.all where store.profileID == profile { store.spacesChanged() }
        return true
    }
}
