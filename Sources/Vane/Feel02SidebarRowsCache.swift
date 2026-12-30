import Foundation

/// A mounted section's topology survives selection, hover and page-metadata updates.
/// Values here describe membership only; row surfaces still observe their live Tabs.
/// Keep the existing accessibility/filtering rules on cache misses, including corrupt
/// overlapping shapes and stashed folders, rather than duplicating the lock logic.
@MainActor final class Feel02SidebarRowsCache {
    final class Snapshot {
        let rows: [SidebarRows.Row]
        /// Not part of `sameRows`: a section keeps its snapshot, and so its native
        /// owners, when only another section's count moved.
        var todayCount: Int
        /// Small outlines retain their unlocked, collapsed children so scrolling and
        /// disclosure reuse native controls. Large outlines keep viewport-only mounting.
        let retainedRows: [SidebarRows.Row]?
        /// Captured from the complete outline, before collapse or authentication filtering.
        let eagerlyMountsVisibleRows: Bool
        /// Membership outlives disclosure, while `rows` remains visibility- and
        /// authentication-filtered. Cached owners must forget actual deletions.
        let structuralRowIDs: Set<String>
        /// Rows inside a folder that asks for authentication, locked or not, read from the
        /// current shape. Cached owners never keep these built while they are hidden.
        var lockedRowIDs: Set<String> = []
        /// Accessible rows under collapsed folders, which a section builds ahead of their
        /// first unfold. Not part of `sameRows`: `structuralRowIDs` covers their membership.
        var foldedRows: [SidebarRows.Row] = []

        init(rows: [SidebarRows.Row], todayCount: Int, retainedRows: [SidebarRows.Row]?,
             eagerlyMountsVisibleRows: Bool = false, structuralRowIDs: Set<String>? = nil) {
            self.rows = rows
            self.todayCount = todayCount
            self.retainedRows = retainedRows
            self.eagerlyMountsVisibleRows = eagerlyMountsVisibleRows
            self.structuralRowIDs = structuralRowIDs ?? Set(rows.map(\.id))
        }

        func sameRows(as other: Snapshot) -> Bool {
            func same(_ a: [SidebarRows.Row], _ b: [SidebarRows.Row]) -> Bool {
                a.count == b.count && zip(a, b).allSatisfy {
                    $0.tab === $1.tab && $0.visible.depth == $1.visible.depth && $0.visible.entry == $1.visible.entry
                }
            }
            let retained: Bool
            switch (retainedRows, other.retainedRows) {
            case (nil, nil): retained = true
            case let (a?, b?): retained = same(a, b)
            default: retained = false
            }
            return retained && same(rows, other.rows) && eagerlyMountsVisibleRows == other.eagerlyMountsVisibleRows
                && structuralRowIDs == other.structuralRowIDs && lockedRowIDs == other.lockedRowIDs
        }
    }

    private struct Key: Equatable {
        let owner: ObjectIdentifier
        let tabs: [ObjectIdentifier]
        let kinds: [TabKind]
        let panes: [[UUID]]
        let shape: Pins
        let pins: Pins
        let today: Pins
        let stashedShapes: [UUID: [Pins]]
        let unlocked: Set<UUID>
        let open: Set<String>
        let tabTrees: Bool
    }

    private var key: Key?
    private var snapshot: Snapshot?

    /// Bounded workaround for nested lazy-stack focus/layout fanout. Count every
    /// tab and folder, including protected/collapsed children and profile favourites.
    /// Larger outlines retain the existing lazy path; this does not solve arbitrary scale.
    nonisolated static func usesBoundedEagerRows(tabCount: Int, folderCount: Int) -> Bool {
        let structuralCount = tabCount + folderCount
        return structuralCount > 40 && structuralCount <= 128
    }

    static func retainsRows(in store: TabStore) -> Bool {
        let folders = store.pins.entries.filter { $0.folder != nil }.count
            + store.todayShape.entries.filter { $0.folder != nil }.count
        return store.tabs.count + folders <= 40
    }

    /// Fails closed: a row whose parent chain cannot be followed counts as locked.
    nonisolated static func lockedRowIDs(in shape: Pins) -> Set<String> {
        let byID = Dictionary(shape.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(shape.entries.filter { entry in
            var parent = entry.parent, depth = 0
            while let id = parent {
                guard let folder = byID[id.uuidString], depth < shape.entries.count else { return true }
                if folder.folder?.requiresAuthentication == true { return true }
                parent = folder.parent; depth += 1
            }
            return false
        }.map(\.id))
    }

    func resolve(in store: TabStore, shape: Pins, tabTrees: Bool = false) -> Snapshot {
        let unlocked = store.unlockedFolders
        // Today's folders fold everything away: its tabs sleep and archive by themselves.
        let open = tabTrees || !shape.entries.contains { $0.folder?.collapsed == true } ? [] : store.openPins
        let next = Key(owner: ObjectIdentifier(store), tabs: store.tabs.map(ObjectIdentifier.init),
            kinds: store.tabs.map(\.kind), panes: store.splits.map(\.tabs), shape: shape,
            pins: store.pins, today: store.todayShape,
            stashedShapes: store.stashes.mapValues { [$0.pins, $0.todayShape] }, unlocked: unlocked, open: open, tabTrees: tabTrees)
        if key == next, let snapshot { return snapshot }
        let accessible = store.accessibleTabs
        let rows = SidebarRows(tabs: accessible, splits: store.splits,
            shape: shape, unlocked: unlocked, open: open, tabTrees: tabTrees).rows
        var expandedRows: [SidebarRows.Row] = []
        if shape.entries.contains(where: { $0.folder?.collapsed == true }) {
            var expanded = shape
            for index in expanded.entries.indices {
                if var folder = expanded.entries[index].folder {
                    folder.collapsed = false
                    expanded.entries[index].row = .folder(folder)
                }
            }
            let originals = Dictionary(shape.entries.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first })
            // Expanding changes disclosure only. Authentication and split-lead filtering
            // still run before constructing retained surfaces, including nested locks.
            expandedRows = SidebarRows(tabs: accessible, splits: store.splits,
                shape: expanded, unlocked: unlocked, tabTrees: tabTrees).rows.map { row in
                    SidebarRows.Row(visible: Pins.Visible(entry: row.tab == nil ? originals[row.id] ?? row.visible.entry : row.visible.entry,
                        depth: row.visible.depth), tab: row.tab)
                }
        }
        let retainedRows = Self.retainsRows(in: store) && shape.entries.count <= 40
            ? (expandedRows.isEmpty ? rows : expandedRows) : nil
        let folders = store.pins.entries.filter { $0.folder != nil }.count
            + store.todayShape.entries.filter { $0.folder != nil }.count
        let result = Snapshot(rows: rows, todayCount: accessible.filter { $0.kind == .today }.count,
            retainedRows: retainedRows,
            eagerlyMountsVisibleRows: Self.usesBoundedEagerRows(tabCount: store.tabs.count, folderCount: folders),
            structuralRowIDs: Set(shape.entries.map(\.id)))
        result.lockedRowIDs = Self.lockedRowIDs(in: shape)
        let shown = Set(rows.map(\.id))
        result.foldedRows = expandedRows.filter { !shown.contains($0.id) }
        key = next
        // The key names every tab, so a Today tab opening re-resolves Pinned too. Its rows
        // are the same: keep the snapshot, which keeps every Pinned owner from rebuilding.
        if let snapshot, snapshot.sameRows(as: result) {
            snapshot.todayCount = result.todayCount
            return snapshot
        }
        snapshot = result
        return result
    }
}
