import Foundation
import vane

/// Moving a tab to another Space and deleting a Space, moved out of Sources/Vane/Spaces.swift.
/// `Spaces.move`, `moveAsync`, `delete` and `deleteAsync` reach these through
/// `SpaceToolsHooks`. User actions only, never per frame.
extension Spaces {
    /// "Move to Space ▸ Work ▸ Pinned". The tab's page is written into the target Space on
    /// disk and the tab is closed here.
    ///
    /// A Space some window has open, or has left since launch, takes the page itself (see
    /// `SharedTabs.hand`). Any other has only its saved list: the url goes there with the page's
    /// history and scroll position, and it loads when that Space is opened.
    @MainActor static func moveTab(_ id: Tab.ID, to spaceID: UUID, as kind: TabKind,
                                from store: TabStore) {
        // A Space kept alive behind a window is newer than its saved list: tabs may have
        // been archived or have navigated. Save it first, or the list appended to below
        // brings the old ones back.
        for owner in TabStore.all where !owner.isPrivate { _ = owner.saveStashedSpace(spaceID) }
        // A private window has no Space and writes nothing down; moving one of its tabs into
        // a Space would put a page the user asked not to be remembered into spaces.json.
        guard !store.isPrivate, !store.isTabLocked(id),
              let tab = store.tabs.first(where: { $0.id == id }),
              let url = tab.pinnedURL, TabAddress.restorable(url),   // home, not the wander
              var space = store.spaces.first(where: { $0.id == spaceID }),
              space.id != store.currentSpaceID
        else { return }
        if SharedTabs.hand(tab, from: store, to: spaceID, as: kind) { return store.spacesChanged() }
        switch kind {
        case .pinned: space.pinnedTabURLs = appending(url, to: space.pinnedTabURLs ?? [])
        default:      space.tabURLs = appending(url, to: space.tabURLs)
        }
        // The state sidecar too, so the tab comes up where it was left rather than reloading
        // from the top — unless it has wandered from its home: then it is handed over the
        // way its × would hand it over, at home with none of the wander's state, or the
        // list would say one page and the sidecar wake it on another.
        var parked = Suspension.SpaceState.load(space: spaceID, profileID: store.profileID,
                                                in: Store.directory)
        // `==`, not `atHome`: in the resume gap a row has no `currentURL` yet, reads as
        // at home, and its snapshot is still the wander's.
        parked[url.absoluteString] = tab.currentURL == url ? tab.snapshot
            : Parked(title: TabStore.homeTitle(known: tab.history.title(for: url), url: url))
        parked[url.absoluteString]?.lastUsed = .now     // moving it is using it
        Suspension.SpaceState.save(parked, space: spaceID, profileID: store.profileID,
                                   in: Store.directory)
        ProfileManager.shared.updateSpace(space)
        // A favourite is global, so moving one to a Space would take it out of every other
        // Space's grid — send it down to Today first, then close it like any other tab.
        if tab.kind != .today { store.move(id, to: .today) }
        store.close(id, moving: true)       // moved, not closed: nothing for ⇧⌘T
        SharedTabs.receiveSavedTab(url, parked: parked[url.absoluteString] ?? Parked(),
                                   kind: kind, in: spaceID, profileID: store.profileID)
        store.spacesChanged()
    }

    /// The profile's own Spaces first, then the strip: Arc's menu lists every profile's
    /// Spaces, and a tab sent to another profile's Space opens there under that profile.
    @MainActor private static func destination(_ id: UUID, from store: TabStore) -> Space? {
        store.spaces.first { $0.id == id } ?? store.strip.first { $0.id == id }
    }

    /// Several tabs go together: one save of the destination, then every tab leaves at once.
    @MainActor static func moveTabsAsync(_ ids: [Tab.ID], to spaceID: UUID, as kind: TabKind,
                                from store: TabStore) async {
        PendingSessionTransactions.begin()
        defer { PendingSessionTransactions.end() }
        // As in `moveTab`: the live Space behind a window is newer than its saved list.
        for owner in TabStore.all where !owner.isPrivate { _ = await owner.saveStashedSpaceAsync(spaceID) }
        // A private window has no Space and writes nothing down; moving one of its tabs into
        // a Space would put a page the user asked not to be remembered into spaces.json.
        guard !store.isPrivate, spaceID != store.currentSpaceID,
              let target = destination(spaceID, from: store) else { return }
        let profile = target.profileID
        let sameProfile = profile == store.profileID
        // A live Space takes the pages themselves; the rest go through its saved list.
        let going = ids.compactMap { id -> (tab: Tab, url: URL)? in
            guard !store.isTabLocked(id), let tab = store.tabs.first(where: { $0.id == id }),
                  let url = tab.pinnedURL, TabAddress.restorable(url),   // home, not the wander
                  accepts(target, tab, from: store) else { return nil }
            return (tab: tab, url: url)
        }
        var rows: [(tab: Tab, url: URL)] = []
        store.movingTogether(Look.tabClose, leaving: going.map { $0.tab.id }) {
            var handed = false
            for (tab, url) in going {
                if sameProfile, SharedTabs.hand(tab, from: store, to: spaceID, as: kind, saving: false) {
                    handed = true
                } else { rows.append((tab, url)) }
            }
            if handed {
                SharedTabs.saveHanded(to: spaceID, from: store)
                store.spacesChanged()
            }
        }
        guard !rows.isEmpty, var space = destination(spaceID, from: store) else { return }
        let destinationBefore = space
        // The state sidecar too, so the tab comes up where it was left rather than reloading
        // from the top — unless it has wandered from its home: then it is handed over the
        // way its × would hand it over, at home with none of the wander's state, or the
        // list would say one page and the sidecar wake it on another.
        var parked = Suspension.SpaceState.load(space: spaceID, profileID: profile,
                                                in: Store.directory)
        for (tab, url) in rows {
            // `==`, not `atHome`: in the resume gap a row has no `currentURL` yet, reads as
            // at home, and its snapshot is still the wander's. Across profiles the title only:
            // the snapshot was drawn with this profile's cookies, the other profile must load fresh.
            parked[url.absoluteString] = sameProfile && tab.currentURL == url ? tab.snapshot
                : Parked(title: TabStore.homeTitle(known: tab.history.title(for: url), url: url))
            parked[url.absoluteString]?.lastUsed = .now     // moving it is using it
        }
        let sourceSpace = store.currentSpaceID
        let sourcePages = rows.map(\.tab.currentURL)
        guard await Suspension.SpaceState.saveAsync(parked, space: spaceID, profileID: profile,
                                                   in: Store.directory),
              store.currentSpaceID == sourceSpace,
              destination(spaceID, from: store) == destinationBefore else { return }
        // Asked again of each: one that was closed, locked or navigated meanwhile stays.
        let moving = zip(rows, sourcePages).filter { row, page in
            row.tab.currentURL == page && store.tabs.contains { $0 === row.tab } && !store.isTabLocked(row.tab.id)
        }.map(\.0)
        for (_, url) in moving {
            switch kind {
            case .pinned: space.pinnedTabURLs = appending(url, to: space.pinnedTabURLs ?? [])
            default:      space.tabURLs = appending(url, to: space.tabURLs)
            }
        }
        guard !moving.isEmpty, ProfileManager.shared.updateSpace(space) else { return }
        store.movingTogether(Look.tabClose, leaving: moving.map { $0.tab.id }) {
            for (tab, url) in moving {
                TidyTitles.carry([url], from: store.profileID, to: profile, name: tab.workspaceName)
                // A favourite is global, so moving one to a Space would take it out of every other
                // Space's grid — send it down to Today first, then close it like any other tab.
                if tab.kind != .today { store.move(tab.id, to: .today) }
                store.close(tab.id, moving: true)       // moved, not closed: nothing for ⇧⌘T
                SharedTabs.receiveSavedTab(url, parked: parked[url.absoluteString] ?? Parked(),
                                           kind: kind, in: spaceID, profileID: profile)
            }
        }
        store.spacesChanged()
        await Session.forgetIfClosed(space: spaceID, in: profile)
    }

    /// Deleting a Space, everything except the asking: its pages to the Archive, the folder
    /// shape forgotten, the Space gone. One function so the sidebar's "Delete Space" and
    /// Settings' minus button cannot disagree about what deleting means — Settings used to
    /// drop the pages and leave the folders behind.
    ///
    /// A profile may have no Spaces. Windows leave the deleted Space, switching to a
    /// survivor when there is one or clearing its tabs when the profile is empty.
    /// Include cold shapes and every in-memory copy, including empty protected folders.
    @MainActor private static func protectedFolders(in id: UUID, profile: UUID) -> [Folder] {
        var shapes = [TabStore.savedShape(.pinned, space: id, profileID: profile),
                      TabStore.savedShape(.today, space: id, profileID: profile)].compactMap { $0 }
        for store in TabStore.all where store.profileID == profile {
            if store.currentSpaceID == id { shapes += [store.pins, store.todayShape] }
            if let stash = store.stashes[id] { shapes += [stash.pins, stash.todayShape] }
        }
        var seen = Set<UUID>()
        return shapes.flatMap(\.entries).compactMap(\.folder).filter {
            $0.requiresAuthentication == true && seen.insert($0.id).inserted
        }
    }

    /// Any profile has a Touch ID folder, saved or live, not unlocked this session. A backup
    /// export carries them all.
    @MainActor package static var hasProtectedFolders: Bool {
        let manager = ProfileManager.shared, auth = FolderAuthentication.shared
        func locked(_ folders: [Folder], _ profile: UUID) -> Bool {
            let grants = auth.grants(for: profile)
            return folders.contains { $0.requiresAuthentication == true && !grants.contains($0.id) }
        }
        return manager.profiles.contains { profile in
            manager.spaces(for: profile.id).contains { locked(protectedFolders(in: $0.id, profile: profile.id), profile.id) }
        } || TabStore.all.contains { store in
            locked((store.pins.entries + store.todayShape.entries).compactMap(\.folder), store.profileID)
        }
    }

    @MainActor private static func canDelete(_ id: UUID, profile: UUID,
                                             authentication: FolderAuthentication) -> Bool {
        let grants = authentication.grants(for: profile)
        return protectedFolders(in: id, profile: profile).allSatisfy { grants.contains($0.id) }
    }

    @discardableResult
    @MainActor static func deleteSpace(_ id: UUID, in profileID: UUID) -> Bool {
        let showing = TabStore.all.filter { $0.profileID == profileID && $0.currentSpaceID == id }
        // Flush the shared live tabs before reading the saved Space.
        guard canDelete(id, profile: profileID, authentication: .shared),
              showing.allSatisfy({ $0.saveCurrentSpace() }) else { return false }
        let all = ProfileManager.shared.spaces(for: profileID)
        // Read the Space back rather than trusting the caller's copy: what is on disk is
        // what is about to be deleted, and it is newer than the copy a menu was built from.
        guard let space = all.first(where: { $0.id == id }),
              canDelete(id, profile: profileID, authentication: .shared),
              ProfileManager.shared.deleteSpace(id, in: profileID) else { return false }
        archiveContents(of: space)
        TabStore.forgetShape(space: id, profileID: profileID)
        rememberTab(nil, in: id)       // and the row saying which tab it was left on
        for store in TabStore.all where store.profileID == profileID {
            // A theme preview can still make `currentSpace` answer with the deleted Space.
            // Clear it before resolving, so the switch cannot be deferred to a view's task.
            if store.previewSpace?.id == id { store.previewSpace = nil }
            if store.currentSpaceID == id { store.resolveStaleSpace() }
            store.spacesChanged()
        }
        return true
    }

    @discardableResult
    @MainActor static func deleteSpaceAsync(_ id: UUID, in profileID: UUID,
                                       authentication: FolderAuthentication = .shared) async -> Bool {
        PendingSessionTransactions.begin()
        defer { PendingSessionTransactions.end() }
        let showing = TabStore.all.filter { $0.profileID == profileID && $0.currentSpaceID == id }
        // Authentication is required before protected URLs can enter the unprotected Archive.
        for folder in protectedFolders(in: id, profile: profileID) {
            let granted = await withCheckedContinuation { continuation in
                authentication.unlock(folder.id, profile: profileID,
                    reason: "Delete the Space containing locked folder “\(folder.name)”.") {
                    continuation.resume(returning: $0)
                }
            }
            guard granted else { return false }
        }
        // Flush the shared live tabs before reading the saved Space. Grants and folder
        // topology may change during authentication or the disk barrier.
        guard showing.allSatisfy({ $0.saveCurrentSpace() }),
              await SessionPersistence.shared.flush(),
              canDelete(id, profile: profileID, authentication: authentication) else { return false }
        let all = ProfileManager.shared.spaces(for: profileID)
        // Read the Space back rather than trusting the caller's copy: what is on disk is
        // what is about to be deleted, and it is newer than the copy a menu was built from.
        guard let space = all.first(where: { $0.id == id }),
              ProfileManager.shared.deleteSpace(id, in: profileID) else { return false }
        archiveContents(of: space)
        TabStore.forgetShape(space: id, profileID: profileID)
        rememberTab(nil, in: id)       // and the row saying which tab it was left on
        for store in TabStore.all where store.profileID == profileID {
            // A theme preview can still make `currentSpace` answer with the deleted Space.
            // Clear it before resolving, so the switch cannot be deferred to a view's task.
            if store.previewSpace?.id == id { store.previewSpace = nil }
            if store.currentSpaceID == id { store.resolveStaleSpace() }
            store.spacesChanged()
        }
        return true
    }

    /// Arc puts a deleted Space's tabs in the Archive rather than dropping them: the Space is
    /// gone, the pages are still findable in the Library.
    @MainActor package static func archiveContents(of space: Space) {
        let history = Store.store(for: space.profileID)
        let entries = (space.tabURLs + (space.pinnedTabURLs ?? [])).compactMap { url -> Archive.Entry? in
            guard TabAddress.restorable(url) else { return nil }
            return Archive.Entry(url: url.absoluteString, title: TabStore.homeTitle(known: history.title(for: url), url: url), at: .now)
        }
        Archive.shared(for: space.profileID).add(entries)
    }
}
