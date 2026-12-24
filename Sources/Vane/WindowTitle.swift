import SwiftUI

/// AppKit exposes this title to the Window menu, accessibility and other applications,
/// even though Vane hides the visual title bar. Keep private pages out of that boundary.
@MainActor package enum WindowTitle {
    package static let preferenceKey = "pageTitlesInWindows"

    static func current(in store: TabStore) -> String {
        text(in: store, tab: store.active, profile: store.profile,
             includePage: UserDefaults.vane.object(forKey: preferenceKey) as? Bool ?? true)
    }

    static func text(in store: TabStore, tab: Tab?, profile: Profile, includePage: Bool) -> String {
        let app = store.isLittle ? "Little Vane" : "Vane"
        guard !store.isPrivate else { return app + " — Incognito" }
        let page = includePage && tab?.currentURL != nil
            ? tab?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" : ""
        if store.isLittle { return compact(page.isEmpty ? app : page) }
        let named = profile.isDefault ? "" : " — " + compact(profile.name, maximumWidth: 160)
        guard !page.isEmpty else { return app + named }
        let suffix = " — " + app + named
        return compact(page, maximumWidth: 480 - width(suffix)) + suffix
    }

    /// The Dock sizes its system-owned window list from NSWindow.title. SwiftUI's
    /// line limits cannot constrain it, so bound the title before publishing it.
    /// Keep both ends to retain the page identity and app/profile suffix, without
    /// changing the full title in the tab model or splitting composed characters.
    private static func width(_ title: String) -> CGFloat {
        // The title is recomposed on every store publication, almost always from the same
        // strings, and measuring them is the whole cost of composing it.
        let font = NSFont.menuFont(ofSize: 0)
        if font != measuredFont { measuredFont = font; measured.removeAll(keepingCapacity: true) }
        if let known = measured[title] { return known }
        let width = (title as NSString).size(withAttributes: [.font: font]).width
        if measured.count >= 256 { measured.removeAll(keepingCapacity: true) }
        measured[title] = width
        return width
    }
    private static var measuredFont: NSFont?
    private static var measured: [String: CGFloat] = [:]

    private static func compact(_ title: String, maximumWidth: CGFloat = 480) -> String {
        if width(title) <= maximumWidth { return title }
        // Bound the measured candidates even for an unusually large document title.
        for count in stride(from: min(title.count - 1, 128), through: 0, by: -1) {
            let candidate = String(title.prefix((count + 1) / 2)) + "…" + String(title.suffix(count / 2))
            if width(candidate) <= maximumWidth { return candidate }
        }
        return "…"
    }
}

/// One title path for ordinary and Little Vane windows, and the page each offers to Handoff,
/// which changes at the same moments. The child observes only the
/// selected page, and its identity changes even when two selected pages have equal titles.
/// SwiftUI releases that observation when selection changes or the page closes.
struct WindowTitleSync: View {
    @EnvironmentObject private var store: TabStore
    @EnvironmentObject private var profiles: ProfileManager
    @ScreenPref(WindowTitle.preferenceKey) private var includePage = true

    var body: some View {
        let profile = profiles.profiles.first { $0.id == store.profileID } ?? store.profile
        Group {
            if let tab = store.active {
                SelectedWindowTitleSync(tab: tab, profile: profile, includePage: includePage)
                    .id(tab.id)
            } else {
                WindowTitleValueSync(value: WindowTitle.text(in: store, tab: nil, profile: profile,
                                                            includePage: includePage), page: nil, tabID: nil)
            }
        }
    }
}

private struct SelectedWindowTitleSync: View {
    @ObservedObject var tab: Tab
    let profile: Profile
    let includePage: Bool
    @EnvironmentObject private var store: TabStore

    var body: some View {
        WindowTitleValueSync(value: WindowTitle.text(in: store, tab: tab, profile: profile,
                                                    includePage: includePage),
                             page: Handoff.page(in: store, tab: tab), tabID: tab.id)
    }
}

private struct WindowTitleValueSync: View {
    let value: String
    let page: URL?
    let tabID: Tab.ID?
    @EnvironmentObject private var store: TabStore

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: value, initial: true) {
                // A departing tab's last queued update cannot rename its replacement.
                // Parked profiles have no window, so their cached hosts cannot write either.
                guard store.active?.id == tabID else { return }
                store.window?.title = value
            }
            // `profileVisible`: a parked profile's cached host has already run for this page.
            .task(id: HandoffOffer(page: page, visible: store.profileVisible)) {
                // Waits out redirects, quick tab switches and Space swipes.
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, store.profileVisible, store.active?.id == tabID else { return }
                Handoff.offer(page, from: store.window)
            }
            .accessibilityHidden(true)
    }
}

private struct HandoffOffer: Equatable {
    let page: URL?
    let visible: Bool
}
