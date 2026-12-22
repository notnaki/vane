import SwiftUI

/// Frozen input and its Space travel together through the async grouping request.
@MainActor package struct TidyPreview: Identifiable {
    package let id = UUID()
    let space: UUID?
    let profile: UUID
    let pages: [UUID: URL?]
    package var groups: [TidyTabs.Group] = []

    package init(store: TabStore) {
        space = store.currentSpaceID
        profile = store.profileID
        let eligible = Set(TidyTabs.candidates(in: store).map(\.id))
        pages = Dictionary(uniqueKeysWithValues: store.tabs.filter { eligible.contains($0.id) }
            .map { ($0.id, $0.currentURL) })
    }

    package func isCurrent(in store: TabStore) -> Bool {
        guard !store.isPrivate, !store.isLittle, profile == store.profileID,
              space == store.currentSpaceID else { return false }
        let eligible = Set(TidyTabs.candidates(in: store).map(\.id))
        return pages.allSatisfy { id, page in
            eligible.contains(id) && store.tabs.first { $0.id == id }?.currentURL == page
        }
    }

    /// Complete a grouping request using its frozen tab and Space snapshot.
    package func finish(in store: TabStore) {
        guard isCurrent(in: store) else {
            Toasts.show("Tabs changed", kind: .info, detail: "Run Tidy again for a fresh proposal.", in: store)
            return
        }
        let reviewed = TidyTabs.reviewed(groups, in: store)
        guard !reviewed.isEmpty else {
            Toasts.show("Nothing to tidy", kind: .info, in: store)
            return
        }
        var proposal = self
        proposal.groups = TidyTabs.deduped(reviewed,
            existing: store.todayShape.entries.compactMap(\.folder).map(\.name))
        if TidyTabs.previewEnabled {
            Motion.list { store.tidyPreview = proposal }
        } else if applyTidyGroups(proposal.groups, to: store) == 0 {
            Toasts.show("Nothing to tidy", kind: .info, in: store)
        }
    }
}

/// Both review and direct application keep the same feedback and undo action.
@MainActor @discardableResult
package func applyTidyGroups(_ groups: [TidyTabs.Group], to store: TabStore) -> Int {
    let count = TidyTabs.apply(groups, to: store)
    guard count > 0 else { return 0 }
    rebuild()
    Toasts.show("Tidied into \(counted(count, "folder"))", icon: .symbol("folder"), action: ("Undo", { [weak store] in
        guard let store else { return }
        TidyTabs.undo(store)
        rebuild()
    }), in: store)
    return count
}

package struct TidyPreviewTabRow: View {
    @ObservedObject var tab: Tab
    @Binding var included: Bool

    package init(tab: Tab, included: Binding<Bool>) {
        self.tab = tab
        _included = included
    }

    package var body: some View {
        SidebarRow(selected: false, dimmed: !included, action: { included.toggle() }) {
            TabIcon(tab: tab, size: Look.rowIcon)
        } label: {
            Text(TidyTitles.title(for: tab))
                .layoutPriority(1)
        } trailing: {
            HStack(spacing: Look.rowSpacing) {
                Text(tab.currentURL?.host ?? "")
                    .font(Look.caption).foregroundStyle(Look.inkTertiary)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(width: 110, alignment: .trailing)
                ZStack {
                    Circle().fill(included ? Look.inkSecondary : .clear)
                    Circle().strokeBorder(Look.inkQuiet, lineWidth: 1)
                    Image(systemName: "checkmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Look.panelFill)
                        .opacity(included ? 1 : 0)
                        .scaleEffect(included ? 1 : 0.5)
                }
                .frame(width: Look.rowIcon, height: Look.rowIcon)
                .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation {
            Toggle(TidyTitles.title(for: tab), isOn: $included).toggleStyle(.checkbox)
        }
        .help(tab.currentURL?.absoluteString ?? "New Tab")
    }
}
