import AppKit
import vane

/// Delete Space and Set Profile: the alert, the saves and the profile transfer. Menu actions
/// only, never per frame; vane reaches them through `SpaceToolsHooks` (see the forwarding
/// `deleteSpace`, `deleteSpaceConfirmed`, `moveSpace` and `moveSpaceAsync` in UI.swift).
@MainActor enum SpaceActions {
    /// Asks before deleting. Shared by the sidebar's Space menu and the Manage Spaces card, so
    /// both routes show the same warning and the same archive behaviour.
    static func deleteSpace(_ space: Space, in store: TabStore) {
        let a = NSAlert()
        a.messageText = "Delete the space “\(space.name)”?"
        a.informativeText = "Its tabs and pinned tabs go to the Archive, where the Library can "
            + "still find them. Nothing in your history, bookmarks or saved passwords is affected."
        a.alertStyle = .critical
        a.addButton(withTitle: "Cancel")
        a.addButton(withTitle: "Delete")
        a.buttons.last?.hasDestructiveAction = true
        guard a.runModal() == .alertSecondButtonReturn else { return }
        Task { @MainActor in _ = await deleteSpaceConfirmedAsync(space, in: store) }
    }

    /// The destructive half of Delete Space, separate from the alert so the browser smoke can
    /// prove that a parked profile's live navigation is archived before the Space disappears.
    @discardableResult
    static func deleteSpaceConfirmed(_ space: Space, in store: TabStore) -> Bool {
        let owners = storesShowing(space)
        guard saveSpaces(in: owners, reportingIn: store) else { return false }
        // A hidden Space can still navigate in a stash. Archive its live snapshot when no
        // store is showing it, before deletion releases the stash.
        if owners.isEmpty {
            for owner in TabStore.all where owner.profileID == space.profileID
                && !owner.saveStashedSpace(space.id) {
                Toasts.show("Couldn’t save Space", kind: .error, in: store)
                return false
            }
        }
        // Closed profiles are skipped by Session.save. Remove the old row before archiving
        // its tabs, so a later restore cannot reopen them inside a surviving Space.
        guard Session.forget(space: space.id, in: space.profileID) else {
            Toasts.show("Couldn’t save session", kind: .error, in: store)
            return false
        }
        guard Spaces.delete(space.id, in: space.profileID) else { return false }
        // `Spaces.delete` has already walked every owner, including parked stores, into a survivor.
        store.spacesChanged()                  // the strip is a dot shorter
        rebuild()
        return true
    }

    @discardableResult
    static func deleteSpaceConfirmedAsync(_ space: Space, in store: TabStore) async -> Bool {
        let owners = storesShowing(space)
        guard await saveSpacesAsync(in: owners, reportingIn: store) else { return false }
        // A hidden Space can still navigate in a stash. Archive its live snapshot when no
        // store is showing it, before deletion releases the stash.
        if owners.isEmpty {
            for owner in TabStore.all where owner.profileID == space.profileID {
                if await owner.saveStashedSpaceAsync(space.id) { continue }
                Toasts.show("Couldn’t save Space", kind: .error, in: store)
                return false
            }
        }
        // Closed profiles are skipped by Session.save. Remove the old row before archiving
        // its tabs, so a later restore cannot reopen them inside a surviving Space.
        guard await Session.forgetAsync(space: space.id, in: space.profileID) else {
            Toasts.show("Couldn’t save session", kind: .error, in: store)
            return false
        }
        guard await Spaces.deleteAsync(space.id, in: space.profileID) else { return false }
        // `Spaces.delete` has already walked every owner, including parked stores, into a survivor.
        store.spacesChanged()                  // the strip is a dot shorter
        rebuild()
        return true
    }

    static func storesShowing(_ space: Space) -> [TabStore] {
        TabStore.all.filter { !$0.isPrivate && !$0.isLittle && $0.currentSpaceID == space.id }
    }

    static func saveSpaces(in owners: [TabStore], reportingIn store: TabStore) -> Bool {
        for owner in owners where !owner.saveCurrentSpace() {
            Toasts.show("Couldn’t save Space", kind: .error, in: store)
            return false
        }
        return true
    }

    static func saveSpacesAsync(in owners: [TabStore], reportingIn store: TabStore) async -> Bool {
        guard saveSpaces(in: owners, reportingIn: store) else { return false }
        guard await SessionPersistence.shared.flush() else {
            Toasts.show("Couldn’t save Space", kind: .error, in: store); return false
        }
        return true
    }

    /// A *store's* profile is fixed for its lifetime — the data store, the cookie jar and the
    /// extension host are all built from it in `TabStore.init` — but a window's is not: the strip
    /// runs across profiles, so a Space that changes profile has only moved along it, and a window
    /// showing it follows in place. See `Windows.hop`.
    static func moveSpace(_ space: Space, to profile: Profile, from store: TabStore) {
        guard profile.id != space.profileID else { return }
        let showing = space.id == store.currentSpaceID
        let owners = storesShowing(space)
        guard saveSpaces(in: owners, reportingIn: store) else { return }
        // A Space no window is showing may still be alive behind one. Its tabs can navigate
        // there, after the disk snapshot made on the way out; save that live stash before the
        // profile transfer drops it. A visible owner remains authoritative when both exist.
        if owners.isEmpty {
            for owner in TabStore.all where owner.profileID == space.profileID
                && !owner.saveStashedSpace(space.id) {
                Toasts.show("Couldn’t save Space", kind: .error, in: store)
                return
            }
        }
        if let saved = ProfileManager.shared.spaces(for: space.profileID).first(where: { $0.id == space.id }),
           ProfileManager.shared.spaceContainsEasels(saved) {
            Toasts.show("Can’t move this Space", kind: .error, detail: "Remove its Easel tabs first. Boards stay in Library.", in: store)
            return
        }
        // Prune a prior crash snapshot before the source Space disappears. This also handles a
        // profile with no open store, which Session.save() below deliberately does not rewrite.
        guard Session.forget(space: space.id, in: space.profileID) else {
            Toasts.show("Couldn’t save session", kind: .error, in: store)
            return
        }
        guard let moved = ProfileManager.shared.moveSpace(space.id, from: space.profileID,
                                                          to: profile.id) else {
            Toasts.show("Couldn’t move Space", kind: .error, in: store)
            return
        }
        // Out of the Space *before* it changes profile, so this store leaves it the way it leaves
        // any Space that has gone from under it — pages down, nothing stashed — rather than being
        // parked still claiming to be in one its own profile no longer owns.
        for owner in owners { owner.resolveStaleSpace(); owner.spacesChanged() }
        store.spacesChanged()
        if showing { store.switchTo(space: moved) }       // which hops the window to `profile`
        rebuild()
        // The crash snapshot may still name the moved Space and carry its tabs under the source
        // profile. Rewrite both profiles now; waiting for the 30-second timer can resurrect a
        // duplicate in the source if Vane exits before then.
        if !Session.save() { Toasts.show("Couldn’t save session", kind: .error, in: store) }
    }

    static func moveSpaceAsync(_ space: Space, to profile: Profile, from store: TabStore) async {
        guard profile.id != space.profileID else { return }
        let showing = space.id == store.currentSpaceID
        let owners = storesShowing(space)
        guard await saveSpacesAsync(in: owners, reportingIn: store) else { return }
        // A Space no window is showing may still be alive behind one. Its tabs can navigate
        // there, after the disk snapshot made on the way out; save that live stash before the
        // profile transfer drops it. A visible owner remains authoritative when both exist.
        if owners.isEmpty {
            for owner in TabStore.all where owner.profileID == space.profileID {
                if await owner.saveStashedSpaceAsync(space.id) { continue }
                Toasts.show("Couldn’t save Space", kind: .error, in: store)
                return
            }
        }
        if let saved = ProfileManager.shared.spaces(for: space.profileID).first(where: { $0.id == space.id }),
           ProfileManager.shared.spaceContainsEasels(saved) {
            Toasts.show("Can’t move this Space", kind: .error, detail: "Remove its Easel tabs first. Boards stay in Library.", in: store)
            return
        }
        // Prune a prior crash snapshot before the source Space disappears. This also handles a
        // profile with no open store, which Session.save() below deliberately does not rewrite.
        guard await Session.forgetAsync(space: space.id, in: space.profileID) else {
            Toasts.show("Couldn’t save session", kind: .error, in: store)
            return
        }
        guard let moved = await ProfileManager.shared.moveSpaceAsync(space.id, from: space.profileID,
                                                          to: profile.id) else {
            Toasts.show("Couldn’t move Space", kind: .error, in: store)
            return
        }
        // Out of the Space *before* it changes profile, so this store leaves it the way it leaves
        // any Space that has gone from under it — pages down, nothing stashed — rather than being
        // parked still claiming to be in one its own profile no longer owns.
        for owner in owners { owner.resolveStaleSpace(); owner.spacesChanged() }
        store.spacesChanged()
        if showing { store.switchTo(space: moved) }       // which hops the window to `profile`
        rebuild()
        // The crash snapshot may still name the moved Space and carry its tabs under the source
        // profile. Rewrite both profiles now; waiting for the 30-second timer can resurrect a
        // duplicate in the source if Vane exits before then.
        Session.enqueueSave()
        if !(await SessionPersistence.shared.flush()) { Toasts.show("Couldn’t save session", kind: .error, in: store) }
    }
}
