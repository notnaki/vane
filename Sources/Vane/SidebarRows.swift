import Foundation

/// Resolve a section once per render. Each row keeps its live tab reference so drawing
/// it does not repeat the UUID-string conversion and strip search used to filter it.
/// This is a local snapshot, rebuilt after changes to the strip, folders or splits.
@MainActor struct SidebarRows {
    package struct Row: Identifiable {
        let visible: Pins.Visible
        let tab: Tab?
        var id: String { visible.id }
    }

    let rows: [Row]

    init(tabs: [Tab], splits: [Split], shape: Pins, unlocked: Set<UUID> = [], tabTrees: Bool = false) {
        let tabsByID = Dictionary(tabs.map { ($0.id.uuidString, $0) },
                                  uniquingKeysWith: { first, _ in first })
        let leadsByPane = Self.splitLeads(tabs: tabs, splits: splits)
        var visibleRows = shape.visible(unlocked: unlocked)
        if tabTrees, shape.entries.contains(where: { $0.branch != nil }) {
            var excluded = Set(leadsByPane.keys.map(\.uuidString))
            for row in visibleRows where row.entry.tab != nil && tabsByID[row.id]?.kind != .today {
                excluded.insert(row.id)
            }
            let tree = TabBranches(visibleRows.map(\.entry), excluding: excluded)
            visibleRows = tree.project(visibleRows)
        } else if !tabTrees {
            for i in visibleRows.indices where visibleRows[i].entry.folded != nil {
                var entry = visibleRows[i].entry
                entry.folded = nil
                visibleRows[i] = .init(entry: entry, depth: visibleRows[i].depth)
            }
        }
        rows = visibleRows.compactMap { visible in
            if visible.entry.folder != nil { return Row(visible: visible, tab: nil) }
            guard let id = visible.entry.tab, let tab = tabsByID[id],
                  leadsByPane[tab.id].map({ $0 == tab.id }) ?? true else { return nil }
            return Row(visible: visible, tab: tab)
        }
    }
    /// Shared by row filtering and pending-editor ownership. Preserve the first
    /// containing split even when restored split membership overlaps.
    static func splitLeads(tabs: [Tab], splits: [Split]) -> [UUID: UUID] {
        let strip = tabs.map { ($0.id, $0.kind) }
        var leadsByPane: [UUID: UUID] = [:]
        for split in splits {
            guard let lead = Split.lead(of: split.tabs, strip: strip) else { continue }
            // Match the store's first containing split, even for overlapping restore data.
            for pane in split.tabs where leadsByPane[pane] == nil { leadsByPane[pane] = lead }
        }
        return leadsByPane
    }

}
