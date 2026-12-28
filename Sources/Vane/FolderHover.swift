import SwiftUI

/// Arc's collapsed-folder hover: a search field over the folder's tabs, each with when it
/// was last visited. Opens beside the row in the favourite preview's child panel, so the
/// hover never takes focus from the page; clicking the field does.
struct FolderHoverList: View {
    let store: TabStore
    let folder: Folder
    let tabs: [Tab]
    let close: () -> Void
    /// The pointer over the panel, or the field holding focus: either keeps the panel open.
    let holding: (Bool) -> Void
    @FocusState private var typing: Bool
    @State private var pointer = false
    @Environment(\.spaceChromeTheme) private var theme
    @State private var query = ""
    @State private var visited: [Tab.ID: Date] = [:]
    /// Rows a live folder owns wear the GitHub mark and its check dot, as in the sidebar.
    @ObservedObject private var live: LiveFoldersState

    init(store: TabStore, folder: Folder, tabs: [Tab], close: @escaping () -> Void,
         holding: @escaping (Bool) -> Void) {
        self.store = store; self.folder = folder; self.tabs = tabs
        self.close = close; self.holding = holding
        _live = ObservedObject(wrappedValue: LiveFoldersState.shared(for: store.profileID))
    }

    static let rowHeight: CGFloat = 36
    nonisolated static func matches(_ titles: [String], _ query: String) -> [Int] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return titles.indices.filter { q.isEmpty || titles[$0].localizedCaseInsensitiveContains(q) }
    }

    private var shown: [Tab] {
        Self.matches(tabs.map(TidyTitles.title(for:)), query).map { tabs[$0] }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search \(folder.shownName)…", text: $query)
                    .textFieldStyle(.plain)
                    .focused($typing)
                    .onSubmit { if let first = shown.first { open(first) } }
            }
            .font(.system(size: 13))
            .padding(.horizontal, 12).frame(height: 34)
            Rectangle().fill(Look.mac ? Color(nsColor: .separatorColor) : .white.opacity(0.12)).frame(height: 1)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(shown) { tab in
                        FolderHoverRow(tab: tab, date: visited[tab.id], noun: folder.live?.noun ?? "pull request") { open(tab) }
                            .environment(\.livePR, folder.live == nil ? nil
                                : store.rowURL(tab.id.uuidString).flatMap { live.row(of: $0, in: folder) })
                    }
                }
                .padding(ChromeMenuLayout.inset)
            }
            .scrollIndicators(.hidden)
            // ponytail: height is fixed by the unfiltered count; the panel sizes once on open.
            .frame(height: CGFloat(min(max(tabs.count, 1), 7)) * Self.rowHeight + ChromeMenuLayout.inset * 2)
        }
        .frame(width: 230)
        // Same surface as the sidebar's menus: Space-tinted near-black with dark ink in Arc
        // style, Liquid Glass following Light and Dark Mode in Mac style.
        // The panel clips to 14 pt corners (`FavouritePreviewPanel`); the glass follows them.
        .floatingSurface(.rect(cornerRadius: 14)) { $0.background(theme.bubble) }
        .barColorScheme()
        .onHover { pointer = $0; holding(pointer || typing) }
        .onChange(of: typing) { _, _ in holding(pointer || typing) }
        .onExitCommand { close() }
        .onAppear {
            // ponytail: one indexed lookup per tab on open; batch it if folders get huge.
            for tab in tabs {
                if let url = tab.currentURL ?? tab.homeURL { visited[tab.id] = store.history.lastVisit(to: url) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Tabs in \(folder.shownName)")
    }

    private func open(_ tab: Tab) {
        close()
        let previous = store.activePageResponder
        store.current = tab.id
        store.focusPage(from: previous)
    }
}

private struct FolderHoverRow: View {
    @ObservedObject var tab: Tab
    let date: Date?
    let noun: String
    let open: () -> Void
    @State private var hovered = false
    @Environment(\.spaceChromeTheme) private var theme
    @Environment(\.livePR) private var pr

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                TabIcon(tab: tab)
                VStack(alignment: .leading, spacing: 0) {
                    Text(TidyTitles.title(for: tab)).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary).lineLimit(1)
                    if let date {
                        Text(date.formatted(.relative(presentation: .named)))
                            .font(Look.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: FolderHoverList.rowHeight).contentShape(.rect)
            .background(hovered ? (Look.mac ? MacSurface.hovered : theme.bubbleHover) : .clear, in: .rect(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityValue(pr.map { [$0.state.says(noun), $0.checks?.says].compactMap(\.self).joined(separator: ", ") } ?? "")
        .onHover { hovered = $0 }
        .animation(Motion.reduced ? nil : Look.quick, value: hovered)
    }
}
