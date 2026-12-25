import SwiftUI

extension Pins {
    /// Parents precede children, so a single forward pass also handles multiple
    /// consecutive generations closing together.
    package mutating func removeTabs(_ remove: (String) -> Bool) {
        guard entries.contains(where: { $0.branch != nil }) else {
            entries.removeAll { $0.tab.map(remove) ?? false }
            return
        }
        var promoted: [UUID: UUID] = [:]
        var roots = Set<UUID>()
        for i in entries.indices {
            guard let tab = entries[i].tab else { continue }
            if let from = entries[i].openedFrom {
                if roots.contains(from) { entries[i].openedFrom = nil }
                else if let ancestor = promoted[from] { entries[i].openedFrom = ancestor }
            }
            if let token = entries[i].branch, remove(tab) {
                if let parent = entries[i].openedFrom { promoted[token] = parent }
                else { roots.insert(token) }
            }
        }
        entries.removeAll { $0.tab.map(remove) ?? false }
    }

    mutating func attachLink(_ child: String, to opener: String) {
        guard let i = index(of: opener), entries[i].tab != nil,
              entries.indices.contains(i + 1), entries[i + 1].tab == child,
              entries[i].parent == entries[i + 1].parent else { return }
        let token = entries[i].branch ?? UUID()
        entries[i].branch = token
        entries[i].folded = false
        entries[i + 1].openedFrom = token
    }
}

/// A branch is always a contiguous run of siblings within one folder. Never follow
/// a stale reference through a folder, a split or a manual reorder.
package struct TabBranches {
    package static let preference = "groupLinkedTabs"
    static var enabled: Bool { UserDefaults.vane.bool(forKey: preference) }
    private(set) var ranges: [Int: Range<Int>] = [:]
    private(set) var parents: [Int: Int] = [:]

    init(_ entries: [Pins.Entry], excluding excluded: Set<String> = []) {
        var stack: [Int] = []
        func finish(_ end: Int) {
            let start = stack.removeLast()
            if end > start + 1 { ranges[start] = start..<end }
        }
        for (i, entry) in entries.enumerated() {
            let eligible = entry.tab != nil && !excluded.contains(entry.id)
            while let last = stack.last {
                if eligible, let from = entry.openedFrom, entries[last].branch == from,
                   entry.parent == entries[last].parent {
                    parents[i] = last
                    break
                }
                finish(i)
            }
            if eligible, entry.branch != nil { stack.append(i) }
        }
        while !stack.isEmpty { finish(entries.count) }
    }

    func project(_ rows: [Pins.Visible]) -> [Pins.Visible] {
        var result: [Pins.Visible] = []
        var depths: [Int: Int] = [:]
        var hiddenUntil = 0
        for (i, row) in rows.enumerated() where i >= hiddenUntil {
            let depth = parents[i].flatMap { depths[$0] }.map { $0 + 1 } ?? row.depth
            depths[i] = depth
            var entry = row.entry
            if parents[i] == nil { entry.openedFrom = nil }
            entry.hiddenTabCount = 0
            // The projected entry doubles as the native sidebar's cache key.
            if let range = ranges[i] {
                entry.folded = entry.folded ?? false
                if entry.folded == true {
                    hiddenUntil = range.upperBound
                    entry.hiddenTabCount = range.count - 1
                }
            } else { entry.folded = nil }
            result.append(.init(entry: entry, depth: min(depth, Pins.maxDepth + 1)))
        }
        return result
    }
}

extension TabStore {
    private var branches: TabBranches {
        TabBranches(todayShape.entries, excluding: Set(splits.flatMap(\.tabs).map(\.uuidString)))
    }

    /// An unrelated tab must not cut an existing branch in half, even when
    /// the opener is a leaf with siblings following it.
    func ungroupedAnchor(for opener: UUID) -> String {
        guard var i = todayShape.index(of: opener),
              todayShape.entries[i].openedFrom != nil || todayShape.entries[i].branch != nil else {
            return opener.uuidString
        }
        let tree = branches
        while let parent = tree.parents[i] { i = parent }
        guard let last = tree.ranges[i]?.last else { return opener.uuidString }
        return todayShape.entries[last].id
    }

    func branchIDs(_ root: UUID) -> [UUID] {
        guard TabBranches.enabled, let i = todayShape.index(of: root), todayShape.entries[i].branch != nil,
              let range = branches.ranges[i] else { return [] }
        let ids = todayShape.entries[range].compactMap { $0.tab.flatMap(UUID.init(uuidString:)) }
        let eligible = Set(accessibleTabs.filter { $0.kind == .today }.map(\.id))
        return ids.count == range.count && eligible.isSuperset(of: ids) ? ids : []
    }

    func toggleBranch(_ root: UUID) {
        guard let i = todayShape.index(of: root), !branchIDs(root).isEmpty else { return }
        Motion.list {
            selection.clear()
            todayShape.entries[i].folded = todayShape.entries[i].folded != true
        }
        saveShape()
    }

    func revealBranch(_ id: UUID) {
        guard TabBranches.enabled, let child = todayShape.index(of: id),
              todayShape.entries[child].openedFrom != nil else { return }
        let tree = branches
        var i = child
        while let parent = tree.parents[i] {
            if todayShape.entries[parent].folded == true { todayShape.entries[parent].folded = false }
            i = parent
        }
    }

    func branchLinks(_ ids: [UUID], markdown: Bool) -> String? {
        guard let root = ids.first, branchIDs(root) == ids else { return nil }
        let byID = Dictionary(accessibleTabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let lines = ids.compactMap { id -> String? in
            guard let tab = byID[id], let url = tab.currentURL else { return nil }
            let link = CleanLink.string(for: url)
            guard markdown else { return link }
            let title = TidyTitles.title(for: tab).split(whereSeparator: { $0.isNewline }).joined(separator: " ")
            let label = (title.isEmpty ? link : title)
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "]", with: "\\]")
            return "- [\(label)](<\(link)>)"
        }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    func selectBranch(_ ids: [UUID]) {
        guard let root = ids.first, branchIDs(root) == ids else { return }
        Motion.list {
            var shape = todayShape
            let members = Set(ids.map(\.uuidString))
            for i in shape.entries.indices where members.contains(shape.entries[i].id) {
                if shape.entries[i].folded == true { shape.entries[i].folded = false }
            }
            todayShape = shape
            selection.selectAll(in: .init(kind: .today, ids: ids))
        }
    }
}

struct BranchMenu: View {
    let store: TabStore
    let tab: Tab

    var body: some View {
        let ids = store.branchIDs(tab.id)
        if !ids.isEmpty {
            Menu("Tree · \(ids.count) Tabs") {
                Button("Select Tree") { store.selectBranch(ids) }
                Button("Copy Tree Links") { copy(ids, markdown: false) }
                Button("Copy as Markdown") { copy(ids, markdown: true) }
                Button("Open in Split View") { perform(ids) { store.splitSelection() } }
                    .disabled(ids.count > Split.maxPanes)
                Button("Save as Folder") {
                    guard store.branchIDs(tab.id) == ids,
                          let folder = store.newFolder(from: tab.id, in: \.todayShape) else { return }
                    for id in ids.dropFirst() { store.move(id, into: folder.id, in: \.todayShape) }
                }
                if !store.isPrivate {
                    let others = store.spaces.filter { $0.id != store.currentSpaceID }
                    if !others.isEmpty {
                        Menu("Move Tabs to Space") {
                            ForEach(others) { space in
                                Button(space.name) {
                                    guard !store.isPrivate, store.branchIDs(tab.id) == ids else { return }
                                    store.moveTabs(ids, toSpace: space.id, as: .today)
                                }
                            }
                        }
                    }
                }
                if Prefs.suspendTabs {
                    Button("Suspend Idle Tabs") {
                        guard store.branchIDs(tab.id) == ids else { return }
                        let selected = Set(ids)
                        let members = store.accessibleTabs.filter { selected.contains($0.id) }
                        Task {
                            for member in members { await Suspension.suspendIfEligible(member, underPressure: true) }
                        }
                    }
                }
                Divider()
                Button(store.isPrivate ? "Close Tree" : "Archive Tree") {
                    guard store.branchIDs(tab.id) == ids else { return }
                    store.leaving(ids) { store.archiveToday(ids) }
                }
            }
        }
    }

    private func copy(_ ids: [UUID], markdown: Bool) {
        guard let links = store.branchLinks(ids, markdown: markdown) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(links, forType: .string)
        Toasts.show("Copied tree links", in: store)
    }

    private func perform(_ ids: [UUID], action: () -> Void) {
        guard store.branchIDs(tab.id) == ids else { return }
        store.selectBranch(ids)
        if store.selectedTabs.map(\.id) == ids { action() }
    }
}

struct ReopenMenu: View {
    let store: TabStore
    let tab: Tab

    static func transferable(_ url: URL?) -> URL? {
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    var body: some View {
        if !store.isPrivate, let url = Self.transferable(tab.currentURL) {
            Menu("Reopen in…") {
                ForEach(ProfileManager.shared.profiles.filter { $0.id != store.profileID }) { profile in
                    Button(profile.name) {
                        guard valid(url), ProfileManager.shared.profiles.contains(profile) else { return }
                        Windows.switchTo(profile: profile).newTab(url)
                    }
                }
                Button("Private Window") {
                    guard valid(url) else { return }
                    _ = Windows.open(isPrivate: true, urls: [url])
                }
            }
        }
    }

    private func valid(_ url: URL) -> Bool {
        !store.isPrivate && tab.currentURL == url && store.accessibleTabs.contains { $0 === tab }
    }
}

struct BranchDisclosure: View {
    let store: TabStore
    let root: UUID
    let folded: Bool
    let hiddenTabCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        let reduced = reduceMotion || batterySaver.isActive
        let label = folded ? "Expand tree" : "Collapse tree"
        Button { store.toggleBranch(root) } label: {
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(BarInk.glyph(selected: false))
                .rotationEffect(.degrees(folded ? 0 : 90))
                .animation(reduced ? nil : Look.quick, value: folded)
                .frame(width: Look.rowInset + Look.folderIndent, height: Look.rowHeight)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(hiddenTabCount == 0 ? "" : hiddenTabCount == 1 ? "1 hidden tab" : "\(hiddenTabCount) hidden tabs")
        .help(label)
    }
}
