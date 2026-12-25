import SwiftUI

extension TabStore {
    /// Complete a bulk Today action on the input turn. Animation must not postpone
    /// model changes or select (and resume) a neighbour that is also being archived.
    @discardableResult package func archiveToday(_ ids: [Tab.ID]) -> Int {
        SharedTabs.flush()
        let eligible = Dictionary(accessibleTabs.filter { $0.kind == .today }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        var seen = Set<Tab.ID>()
        // Folder archive can temporarily reverse the strip while unpinning its
        // members. Archive and Reopen Closed Tab must retain the caller's order.
        let doomed = ids.compactMap { id -> Tab? in
            guard seen.insert(id).inserted else { return nil }
            return eligible[id]
        }
        return finishArchivingToday(doomed.map { (tab: $0, stashed: nil) })
    }

    package func finishArchivingToday(_ doomed: [(tab: Tab, stashed: UUID?)]) -> Int {
        guard !doomed.isEmpty else { return 0 }
        let removing = Set(doomed.map { $0.tab.id })
        if !isPrivate {
            let entries = doomed.compactMap { item -> Archive.Entry? in
                let tab = item.tab
                guard let url = tab.currentURL, TabAddress.restorable(url) else { return nil }
                let title = TidyTitles.title(for: tab)
                return Archive.Entry(url: url.absoluteString,
                    title: title.isEmpty ? url.absoluteString : title, at: .now,
                    space: item.stashed ?? currentSpaceID, littleArc: isLittle ? true : nil)
            }
            Archive.shared(for: profileID).add(entries)
            // Stashed auto-archives historically leave no Reopen Closed Tab entry.
            for item in doomed where item.stashed == nil { ClosedTabs.push(item.tab) }
        }
        Motion.animate(Look.tabClose) {
            sidebarObservation.withCompletedChanges {
                // Every live window and stash must release its references before
                // retiring the pages. Each window chooses its final selection once.
                SharedTabs.removeToday(removing, from: self)
                removeArchivedTodayTabs(removing)
                var changedStash = false
                for space in Array(stashes.keys) {
                    if stashes[space]?.remove(removing) == true { changedStash = true }
                }
                if changedStash { sidebarPreviewInvalidated.send() }
                Set(doomed.compactMap(\.stashed)).forEach(writeStash)
                for item in doomed {
                    item.tab.tearDown()
                    if item.stashed == nil {
                        MediaState.shared.forget(item.tab.id)
                        LiveFoldersHooks.forgetAuthTab(profileID, item.tab.id)
                    }
                }
            }
        }
        focusPage()
        return doomed.count
    }

    /// Reference removal shared by the initiating window and its peers. Archiving
    /// and page retirement belong only to the initiating window.
    func removeArchivedTodayTabs(_ ids: Set<Tab.ID>) {
        let previous = tabs
        let remaining = previous.filter { !ids.contains($0.id) }
        guard remaining.count != previous.count else { return }
        let selected = current
        var next: Tab.ID?
        var remainingSplits: [Split] = []
        for split in splits {
            let survivors = split.tabs.filter { !ids.contains($0) }
            var reduced: Split? = split
            for id in split.tabs where ids.contains(id) { reduced = reduced?.removing(id) }
            if let reduced { remainingSplits.append(reduced) }
            else if let survivor = survivors.first {
                remaining.first { $0.id == survivor }?.lastActive = .now
            }
            if let selected, split.contains(selected), ids.contains(selected) {
                next = reduced?.activeTab ?? survivors.first
            }
        }
        if let selected, ids.contains(selected), next == nil,
           let index = previous.firstIndex(where: { $0.id == selected }) {
            // Past any tab in a locked folder, which cannot be shown.
            let reachable = Set(accessibleTabs.map(\.id)).subtracting(ids)
            let open = previous.indices.filter { previous[$0].kind == .today && reachable.contains(previous[$0].id) }
            next = (open.first { $0 > index } ?? open.last).map { previous[$0].id } ?? openPinHandover
        }
        var shape = todayShape
        let rowIDs = Set(ids.map(\.uuidString))
        shape.removeTabs(rowIDs.contains)
        shape.removeEmptyFolders()
        var keptSelection = selection
        keptSelection.keep(remaining.map(\.id))
        tabs = remaining
        if shape != todayShape { todayShape = shape }
        if remainingSplits != splits { splits = remainingSplits }
        if keptSelection != selection { selection = keptSelection }
        if let renamingTab, ids.contains(renamingTab) { self.renamingTab = nil }
        if let selected, ids.contains(selected) { current = next }
        extensions.sync()
    }
}

extension Stash {
    /// Retire a set together, filtering the strip and shapes once. Stashed selection
    /// remains empty when its page leaves; no background neighbour is resumed.
    @MainActor @discardableResult mutating func remove(_ ids: Set<Tab.ID>) -> Bool {
        let remaining = tabs.filter { !ids.contains($0.id) }
        guard remaining.count != tabs.count else { return false }
        let rows = Set(ids.map(\.uuidString))
        tabs = remaining
        pins.entries.removeAll { rows.contains($0.id) }
        todayShape.removeTabs(rows.contains)
        todayShape.removeEmptyFolders()
        splits = splits.compactMap { split in
            var reduced: Split? = split
            for id in split.tabs where ids.contains(id) { reduced = reduced?.removing(id) }
            return reduced
        }
        if let current, ids.contains(current) { self.current = nil }
        return true
    }
}
