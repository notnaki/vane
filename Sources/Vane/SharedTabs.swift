import AppKit
import WebKit

/// Windows keep their own selection and chrome, but a Space has one set of live tabs.
/// Identity, rather than URL, is the sharing boundary: two separately opened copies of a
/// page stay separate. Private and Little Vane windows keep their own pages.
@MainActor package enum SharedTabs {
    private static var updating = false
    private final class PendingStore {
        weak var value: TabStore?
        package init(_ store: TabStore) { value = store }
    }
    private static var pending: [PendingStore] = []
    private static var flushQueued = false

    static func schedule(from store: TabStore) {
        guard store.sharingReady, store.sharesTabs, !updating, !store.sharedUpdateQueued else { return }
        store.sharedUpdateQueued = true
        pending.append(PendingStore(store))
        guard !flushQueued else { return }
        flushQueued = true
        DispatchQueue.main.async {
            flushQueued = false
            flush()
        }
    }

    /// Finish pending row/folder mutations before saving or leaving a Space. Coalescing
    /// keeps intermediate states of a drag, split or folder move out of other windows.
    package static func flush() {
        guard !updating else { return }
        let changes = pending
        pending.removeAll()
        for change in changes {
            guard let store = change.value else { continue }
            store.sharedUpdateQueued = false
            guard TabStore.all.contains(where: { $0 === store }) else { continue }
            synchronize(from: store)
        }
    }

    static func favourites(for store: TabStore) -> [Tab] {
        TabStore.all.first { $0 !== store && $0.sharesTabs && $0.profileID == store.profileID }?
            .tabs.filter { $0.kind == .favourite } ?? []
    }

    static func state(for store: TabStore, space: UUID?) -> Stash? {
        state(profileID: store.profileID, space: space, excluding: store)
    }

    /// Preview a not-yet-mounted profile using the same source as its initializer.
    static func state(profileID: UUID, space: UUID?, excluding store: TabStore? = nil) -> Stash? {
        guard let space else { return nil }
        let peers = TabStore.all.filter {
            $0 !== store && $0.sharesTabs && $0.profileID == profileID
        }
        let live = peers.filter { $0.currentSpaceID == space }
        if let source = live.first(where: { $0.window?.isKeyWindow == true }) ?? live.first {
            return state(of: source)
        }
        for other in peers {
            if let kept = other.stashes[space], kept.fingerprint == other.fingerprint(of: space) {
                return kept
            }
        }
        return nil
    }

    private static func state(of store: TabStore) -> Stash {
        let tabs = store.tabs.filter { $0.kind != .favourite }
        let ids = Set(tabs.map(\.id))
        return Stash(tabs: tabs, pins: store.pins, todayShape: store.todayShape,
                     splits: store.splits.filter { $0.tabs.allSatisfy(ids.contains) },
                     current: store.current.flatMap { ids.contains($0) ? $0 : nil },
                     fingerprint: nil)
    }

    /// Older session files can contain genuinely different tabs in windows showing the
    /// same Space. Keep every identity, while a repeated identity reuses its live object.
    static func mergeRestored(_ store: TabStore) {
        guard store.sharesTabs, let shared = state(for: store, space: store.currentSpaceID) else { return }
        let ids = Set(store.tabs.map(\.id))
        store.tabs += shared.tabs.filter { !ids.contains($0.id) }
        let favourites = favourites(for: store)
        store.tabs += favourites.filter { !ids.contains($0.id) }
        store.splits = shared.splits
        store.normaliseSections()
        store.syncShapes()
    }

    package static func synchronize(from store: TabStore) {
        guard store.sharingReady, store.sharesTabs, !updating else { return }
        updating = true
        defer { updating = false }
        let favourites = store.tabs.filter { $0.kind == .favourite }
        for tab in store.tabs { tab.sharedSpaceID = tab.kind == .favourite ? nil : store.currentSpaceID }
        let shared = state(of: store)
        var displaced: [Tab] = []
        var protectionStores = [store]
        for other in TabStore.all where other !== store && other.sharesTabs
            && other.profileID == store.profileID {
            // Publish the peer's sidebar once, with its completed outline and selection.
            other.sidebarObservation.withCompletedChanges {
                let previous = other.tabs
                let heldBefore = other.everyTab
                // Every published write synchronously re-renders the other window's sidebar,
                // even when it stores what is already there. A Space switch synchronizes every
                // peer window, most of which only keep their own unchanged rows; write only
                // what differs, as `syncShapes` does.
                if other.currentSpaceID == store.currentSpaceID {
                    if !other.tabs.elementsEqual(store.tabs, by: ===) { other.tabs = store.tabs }
                    if other.pins != store.pins { other.pins = store.pins }
                    if other.todayShape != store.todayShape { other.todayShape = store.todayShape }
                    protectionStores.append(other)
                    // Pane focus follows each window's own selection.
                    let remembered = other.splits
                    let splits = store.splits.map { split in
                        let focus = other.current.flatMap { split.contains($0) ? $0 : nil }
                            ?? remembered.first { Set($0.tabs) == Set(split.tabs) }?.activeTab
                        return focus.map { split.focusing($0) } ?? split
                    }
                    if splits != other.splits { other.splits = splits }
                } else {
                    let kept = favourites + other.tabs.filter {
                        $0.kind != .favourite && $0.sharedSpaceID == other.currentSpaceID
                    }
                    if !other.tabs.elementsEqual(kept, by: ===) { other.tabs = kept }
                    other.syncShapes()
                    let ids = Set(other.tabs.map(\.id))
                    let splits = other.splits.compactMap { split in
                        split.tabs.filter { !ids.contains($0) }.reduce(Optional(split)) { $0?.removing($1) }
                    }
                    if splits != other.splits { other.splits = splits }
                }
                if let space = store.currentSpaceID, let kept = other.stashes[space] {
                    var replacement = shared
                    replacement.current = kept.current.flatMap { id in shared.tabs.contains { $0.id == id } ? id : nil }
                    replacement.splits = shared.splits.map { split in
                        let focus = replacement.current.flatMap { split.contains($0) ? $0 : nil }
                            ?? kept.splits.first { Set($0.tabs) == Set(split.tabs) }?.activeTab
                        return focus.map { split.focusing($0) } ?? split
                    }
                    replacement.fingerprint = kept.fingerprint
                    other.stashes[space] = replacement
                }
                for id in Array(other.stashes.keys) where id != store.currentSpaceID {
                    guard var kept = other.stashes[id] else { continue }
                    for tab in kept.tabs where tab.kind == .favourite || tab.sharedSpaceID != id {
                        _ = kept.remove(tab.id)
                    }
                    other.stashes[id] = kept
                }
                reconcileSelection(in: other, previously: previous)
                let heldAfter = Set(other.everyTab.map(ObjectIdentifier.init))
                displaced += heldBefore.filter { !heldAfter.contains(ObjectIdentifier($0)) }
                other.extensions.sync()
            }
        }
        // Copy all folder shapes, then capture every window before releasing shared pages.
        for holder in protectionStores { holder.captureLockedFolderBackdrop() }
        for holder in protectionStores { holder.enforceFolderLocksAfterSync() }
        release(displaced)
        refreshPresentation()
    }

    /// Stashes mirrored from this live strip now describe the newly saved disk state.
    static func didSave(space: UUID, from store: TabStore) {
        let fingerprint = store.fingerprint(of: space)
        let ids = store.tabs.filter { $0.kind != .favourite }.map(\.id)
        for other in TabStore.all where other.profileID == store.profileID {
            if other.stashes[space]?.tabs.map(\.id) == ids {
                other.stashes[space]?.fingerprint = fingerprint
            }
        }
    }

    /// The windows showing `space`, or keeping it alive behind another, that can take the page
    /// itself. Nil when there is only the saved Space to add it to.
    private static func takers(of tab: Tab, from store: TabStore, to space: UUID,
                               as kind: TabKind) -> (shown: TabStore?, kept: [TabStore])? {
        let peers = TabStore.all.filter { $0.sharesTabs && $0.profileID == store.profileID }
        let shown = peers.first { $0.currentSpaceID == space }
        // Edited on disk since a window left it, a Space is rebuilt from there instead.
        let saved = store.fingerprint(of: space)
        let kept = peers.filter { $0.stashes[space]?.fingerprint == saved }
        guard let there = shown?.tabs ?? kept.first?.stashes[space]?.tabs, let url = tab.pinnedURL,
              !there.contains(where: { $0.kind == kind && $0.pinnedURL == url }) else { return nil }
        return (shown, kept)
    }

    /// Whether Move to Space would leave the page as it is (`hand`), not load it again.
    static func keepsPage(_ tab: Tab, from store: TabStore, to space: UUID, as kind: TabKind) -> Bool {
        tab.atHome && takers(of: tab, from: store, to: space, as: kind) != nil
    }

    /// Move to Space, when the Space is on another window's screen or kept alive behind one: the
    /// page goes over as it is, a half-written form or a song and all, and the pages already
    /// there stay. False when there is only the saved Space to add it to.
    ///
    /// `saving: false` leaves the write to the caller's own `saveHanded`, after a run of tabs.
    package static func hand(_ tab: Tab, from store: TabStore, to space: UUID, as kind: TabKind,
                             saving: Bool = true) -> Bool {
        flush()
        guard let url = tab.pinnedURL, let (shown, kept) = takers(of: tab, from: store, to: space, as: kind) else { return false }
        // Away from its home, it is handed over the way its × would: the row is its home page.
        store.sendHome(tab)
        // A favourite is the profile's: out of the grid first, so it leaves like any other tab.
        if tab.kind != .today { store.move(tab.id, to: .today) }
        store.close(tab.id, handing: { tab in
            tab.sharedSpaceID = space
            tab.kind = kind
            tab.lastQuiet = .now            // moving it is using it
            TidyHooks.refreshTitle(tab)
            if let shown {
                shown.tabs.insert(tab, at: TabStore.clampedDestination(others: shown.tabs.map(\.kind), moving: kind,
                                                                       to: shown.tabs.count))
                shown.syncShapes()
            } else {
                for peer in kept { peer.stashes[space]?.append(tab) }
            }
        })
        if let shown { synchronize(from: shown) } else { refreshPresentation() }
        if saving { saveHanded(to: space, from: store) }
        // A Space saved without a layout keeps its rows' names by address only.
        TidyTitles.carry([url], from: store.profileID, to: store.profileID, name: tab.workspaceName)
        return true
    }

    /// Write down the live Space that `hand` gave pages to.
    package static func saveHanded(to space: UUID, from store: TabStore) {
        let peers = TabStore.all.filter { $0.sharesTabs && $0.profileID == store.profileID }
        if let shown = peers.first(where: { $0.currentSpaceID == space }) { shown.saveCurrentSpace(); return }
        let saved = store.fingerprint(of: space)
        peers.first { $0.stashes[space].map { $0.fingerprint == saved } ?? false }?.writeStash(space)
    }

    /// A disk-backed Move to Space must reach a live destination before its next save.
    package static func receiveSavedTab(_ url: URL, parked: Parked, kind: TabKind,
                                in space: UUID, profileID: UUID) {
        flush()
        guard let holder = TabStore.all.first(where: {
            $0.sharesTabs && $0.profileID == profileID && $0.currentSpaceID == space
        }), !holder.tabs.contains(where: { $0.kind == kind && $0.pinnedURL == url }) else { return }
        let tab = holder.newBlankTab(focus: false, as: kind)
        tab.open(url, parked: parked)
        synchronize(from: holder)
    }

    private static func reconcileSelection(in store: TabStore, previously: [Tab]) {
        let ids = Set(store.tabs.map(\.id))
        // An in-place `keep` publishes the selection even when every ticked row survives.
        var selection = store.selection
        selection.keep(Array(ids))
        if selection != store.selection { store.selection = selection }
        if let id = store.renamingTab, !ids.contains(id) { store.renamingTab = nil }
        guard let selected = store.current, !ids.contains(selected) else { return }
        let i = previously.firstIndex { $0.id == selected } ?? 0
        let rest = store.tabs
        let neighbour = min(i, max(0, rest.count - 1))
        store.current = store.unlocked(rest.indices.contains(neighbour) && rest[neighbour].kind == .today
            ? rest[neighbour].id : nil) ?? store.openPinHandover
    }

    /// Remove the identity everywhere before its page is torn down, without re-archiving
    /// it or adding a second entry to Reopen Closed Tab.
    static func remove(_ id: UUID, from source: TabStore) {
        guard source.sharesTabs else { return }
        let wasUpdating = updating
        updating = true
        defer { updating = wasUpdating }
        for store in TabStore.all where store !== source && store.sharesTabs
            && store.profileID == source.profileID {
            let previous = store.tabs
            store.tabs.removeAll { $0.id == id }
            store.pins.remove(tab: id.uuidString)
            store.todayShape.remove(tab: id.uuidString)
            store.todayShape.removeEmptyFolders()
            let pane = store.dropPane(id)
            if store.current == id, let pane { store.current = pane }
            for space in Array(store.stashes.keys) { _ = store.stashes[space]?.remove(id) }
            reconcileSelection(in: store, previously: previous)
            store.extensions.sync()
        }
    }

    /// Bulk Today removal must not reconcile selection once per doomed neighbour.
    static func removeToday(_ ids: Set<UUID>, from source: TabStore) {
        guard source.sharesTabs else { return }
        let wasUpdating = updating
        updating = true
        defer { updating = wasUpdating }
        for store in TabStore.all where store !== source && store.sharesTabs
            && store.profileID == source.profileID {
            store.sidebarObservation.withCompletedChanges {
                store.removeArchivedTodayTabs(ids)
                var changedStash = false
                for space in Array(store.stashes.keys) {
                    if store.stashes[space]?.remove(ids) == true { changedStash = true }
                }
                if changedStash { store.sidebarPreviewInvalidated.send() }
            }
        }
    }

    /// Closing a window or dropping a stash releases only pages nobody else holds.
    package static func release(_ tabs: [Tab], excluding store: TabStore? = nil) {
        guard !tabs.isEmpty else { return }
        let retained = Set(TabStore.all.filter { $0 !== store }.flatMap(\.everyTab)
            .map(ObjectIdentifier.init))
        for tab in tabs where !retained.contains(ObjectIdentifier(tab)) { tab.tearDown() }
    }

    /// Elect one host per page. Different pages in background windows stay live; only
    /// another presentation of the same tab needs a snapshot.
    package static func refreshPresentation() {
        refreshPresentation(only: nil)
    }

    /// Selection only changes visibility for its old/new pages and their split panes.
    /// Structural/window changes still use the full refresh above.
    static func refreshPresentation(changingSelectionIn store: TabStore, previous: UUID?) {
        var affected = Set([previous, store.current].compactMap { $0 })
        for split in store.splits where split.tabs.contains(where: affected.contains) {
            affected.formUnion(split.tabs)
        }
        refreshPresentation(only: affected)
    }

    private static func refreshPresentation(only affected: Set<UUID>?) {
        let stores = TabStore.all.filter { $0.window != nil }
        // Build membership once per window, including stashed Spaces. Focus changes used
        // to rebuild everyTab and search the whole session once for each individual tab.
        // Object identity matters here: distinct objects can carry the same restored ID.
        var holdersByTab: [ObjectIdentifier: [Int]] = [:]
        var ordered: [Tab] = []
        var seen = Set<UUID>()
        let onScreen = stores.map { store in
            store.window?.isMiniaturized == false
                ? Set(store.onScreenTabs.map(ObjectIdentifier.init)) : []
        }
        let keyWindows = stores.map { $0.window?.isKeyWindow == true }
        for (index, store) in stores.enumerated() {
            var held = Set<ObjectIdentifier>()
            for tab in store.everyTab where affected?.contains(tab.id) ?? true {
                if held.insert(ObjectIdentifier(tab)).inserted {
                    holdersByTab[ObjectIdentifier(tab), default: []].append(index)
                }
                if seen.insert(tab.id).inserted { ordered.append(tab) }
            }
        }
        for tab in ordered {
            let identity = ObjectIdentifier(tab)
            let holders = holdersByTab[identity] ?? []
            if holders.count == 1, tab.windowSnapshot != nil { tab.windowSnapshot = nil }
            let visible = holders.filter { onScreen[$0].contains(identity) }
            let owner = visible.first { keyWindows[$0] }
                ?? visible.first { stores[$0].windowID == tab.presentationOwner }
                ?? visible.first
                ?? holders.first { stores[$0].windowID == tab.presentationOwner }
                ?? holders.first
            guard let owner else { continue }
            claim(tab, in: stores[owner])
        }
        for tab in ordered where tab.inMeetCall || MeetCall.supports(tab.currentURL) {
            CallPopout.presentationChanged(tab)
        }
    }

    private static func claim(_ tab: Tab, in store: TabStore) {
        // Invalidate a pending snapshot even when the user has returned to the current
        // owner: a late callback must never move the page back to a window just left.
        tab.presentationGeneration += 1
        let generation = tab.presentationGeneration
        guard tab.presentationOwner != store.windowID else { return }
        if let session = tab.easelSession,
           let previous = TabStore.all.first(where: { $0.windowID == tab.presentationOwner }),
           let host = EaselTabPage.host(session, in: previous.window?.contentView),
           let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let image = NSImage(size: host.bounds.size)
            image.addRepresentation(bitmap)
            tab.windowSnapshot = image
        }
        if tab.presentationOwner != nil, let web = tab.existingWeb, web.window != nil,
           !web.isOutOfSight, !tab.suspended {
            // The page moves on the snapshot or a deadline, whichever comes first: WebKit
            // may never answer for a window ⌘N just covered, and waiting for it left the
            // new window blank while the old one kept the page.
            let handOff: @MainActor @Sendable (NSImage?) -> Void = { [weak tab, weak store, weak web] image in
                guard let tab, let store, let web,
                      tab.presentationGeneration == generation, tab.existingWeb === web,
                      TabStore.all.contains(where: { $0 === store }),
                      store.everyTab.contains(where: { $0 === tab }) else { return }
                // A deadline win drops an older handoff's picture rather than show it.
                if image != nil || tab.presentationOwner != store.windowID { tab.windowSnapshot = image }
                if tab.presentationOwner != store.windowID { install(tab, in: store) }
            }
            let configuration = WKSnapshotConfiguration()
            configuration.afterScreenUpdates = false
            web.takeSnapshot(with: configuration) { image, _ in
                MainActor.assumeIsolated { handOff(image) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                MainActor.assumeIsolated { handOff(nil) }
            }
        } else {
            install(tab, in: store)
        }
    }

    private static func install(_ tab: Tab, in store: TabStore) {
        store.wire(tab)
        tab.presentationOwner = store.windowID
        if store.current == tab.id { store.focusPage() }
    }
}

extension TabStore {
    package var sharesTabs: Bool { !isPrivate && !isLittle && currentSpaceID != nil }
    package func ownsPage(_ tab: Tab) -> Bool { tab.presentationOwner == windowID || !sharesTabs }
}
