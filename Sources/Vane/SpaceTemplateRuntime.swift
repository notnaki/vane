import AppKit

extension TabStore {
    /// Capture identities and chrome without reading interactionState or waking a page.
    package func workspaceLayout() -> SpaceLayout {
        SharedTabs.flush()
        return Self.workspaceLayout(tabs: tabs, pins: pins, today: todayShape,
                                    splits: splits, selected: current, profile: profileID)
    }

    /// The rows of a Space this window shows, or keeps behind it.
    package func workspaceLayout(of space: Space) -> SpaceLayout? {
        guard !isPrivate, !isLittle, space.profileID == profileID else { return nil }
        if space.id == currentSpaceID { return workspaceLayout() }
        return stashes[space.id].map {
            Self.workspaceLayout(tabs: $0.tabs, pins: $0.pins, today: $0.todayShape,
                                 splits: $0.splits, selected: $0.current, profile: profileID)
        }
    }

    static func workspaceLayout(tabs: [Tab], pins: Pins, today: Pins, splits: [Split],
                                selected: UUID?, profile: UUID) -> SpaceLayout {
        let mine = tabs.filter { $0.kind != .favourite }
        let pages = mine.compactMap { tab -> SpaceLayout.Page? in
            guard let saved = tab.pinnedURL, TabAddress.restorable(saved) else { return nil }
            // A pinned row on a page that can't be saved (an extension's, a blob) is kept at
            // its home, as the session file does, or it would lose its name and folder.
            let here = tab.currentURL.flatMap { TabAddress.restorable($0) ? $0 : nil }
            guard let url = here ?? (tab.stays ? saved : nil) else { return nil }
            return .init(id: tab.id, url: url, kind: tab.kind, title: TidyTitles.title(for: tab),
                         customName: tab.workspaceName ?? TidyTitles.portableOverride(for: saved, in: profile, besides: tab),
                         home: tab.kind == .pinned ? saved : nil)
        }
        let kept = Set(pages.map { $0.id.uuidString })
        let saved = splits.compactMap { split -> Split.Saved? in
            let surviving = split.tabs.enumerated().filter { kept.contains($0.element.uuidString) }
            guard surviving.count >= 2 else { return nil }
            return .init(urls: surviving.map { item in pages.first { $0.id == item.element }!.url.absoluteString },
                         vertical: split.vertical, active: surviving.firstIndex { $0.offset == split.active } ?? 0,
                         ids: surviving.map { $0.element.uuidString },
                         weights: Split.normalised(surviving.map { split.weights[$0.offset] }))
        }
        var pinShape = pins.mapped { kept.contains($0) ? $0 : nil }
        var todayShape = today.mapped { kept.contains($0) ? $0 : nil }
        pinShape.sync(tabs: pages.filter { $0.kind == .pinned }.map { $0.id.uuidString })
        todayShape.sync(tabs: pages.filter { $0.kind == .today }.map { $0.id.uuidString })
        return SpaceLayout(tabs: pages, pins: pinShape, today: todayShape, splits: saved,
            selected: selected.flatMap { kept.contains($0.uuidString) ? $0 : nil }, omitted: mine.count - pages.count)
    }

    /// Legacy readers use the URL lists; this reader additionally restores distinct rows.
    @discardableResult
    func restoreWorkspaceLayout(_ space: Space, parked: [String: Parked], reusing open: [Tab] = []) -> Bool {
        guard let layout = space.layout, layout.matches(space), (try? layout.validate()) != nil else { return false }
        let unnamed = layout.pins.inLiveFolders
        let restored = layout.tabs.map { page in
            let live = open.first { $0.id == page.id && $0.kind == page.kind && $0.pinnedURL == page.savedURL }
            // Its successor has its id, which closing it later would clear up after.
            if live == nil { SharedTabs.release(open.filter { $0.id == page.id }) }
            let tab = live ?? makeBlankTab(as: page.kind, id: page.id)
            // None saved: named by its address, like any other row. "" is the page's own title.
            tab.workspaceName = page.customName.flatMap { TidyTitles.restoredName($0, at: page.savedURL, in: profileID, besides: tab) }
            if live == nil {
                tab.restore(url: page.url, home: page.home,
                            parked: parked[page.savedURL.absoluteString] ?? Parked(title: page.title),
                            freezesName: !unnamed.contains(page.id.uuidString))
            }
            return tab
        }
        Motion.list {
            tabs += TabKind.allCases.flatMap { kind in restored.filter { $0.kind == kind } }
            pins = layout.pins; todayShape = layout.today
            applyOrder(.pinned); applyOrder(.today)
        }
        applySplits(layout.splits)
        current = layout.selected ?? tabs.first { $0.kind == .today }?.id ?? tabs.first { $0.kind == .pinned }?.id
        return true
    }

    /// Session entries already carry page state; only recover the identity-based folders.
    func applyWorkspaceFolders(_ layout: SpaceLayout) {
        let ids = Set(tabs.filter { $0.kind != .favourite }.map(\.id))
        guard Set(layout.tabs.map(\.id)) == ids, (try? layout.validate()) != nil else { return }
        pins = layout.pins; todayShape = layout.today
        applyOrder(.pinned); applyOrder(.today)
    }
}

/// A sheet request fixes its profile and source Space so a profile hop cannot save elsewhere.
package struct WorkspaceSheetRequest: Identifiable {
    package let id = UUID()
    package let profileID: UUID
    package let sourceID: UUID?
    package let saving: Bool
    package var creatingSpace = false
    package var sourceProfileID: UUID? = nil
    package var creationName: String? = nil
}

extension TabStore {
    package func showWorkspaceTemplates(saving: Bool = false, for profileID: UUID? = nil,
                                creatingSpace: Bool = false, creationName: String? = nil) {
        guard !isPrivate, !isLittle, !saving || currentSpaceID != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isPrivate, !isLittle else { return }
            guard !creatingSpace || self.creatingSpace else { return }
            workspaceSheet = .init(profileID: profileID ?? self.profileID, sourceID: currentSpaceID, saving: saving,
                                   creatingSpace: creatingSpace, sourceProfileID: self.profileID,
                                   creationName: creationName)
        }
    }
}
