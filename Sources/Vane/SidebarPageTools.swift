import SwiftUI
import WebKit

package enum SidebarToolPreferences {
    package static let countKey = "sidebarSpaceTabCount"
    package static let sleepingKey = "sleepingTabIndicators"
    package static let arrowsKey = "commandBarActionIconsOnly"
    package static let glassKey = "glassMenusAndCommandBar"

    @MainActor static var sleeping: Bool {
        ScreenPrefs.shared.value(for: sleepingKey, in: .vane) as? Bool ?? false
    }

    package static let toolsKey = "sidebarShowsPageTools"
    package static let pinsKey = "sidebarPinLayout"
    package static let popupKey = "sidebarExtensionPlacement"
    package enum Placement: String { case standard, beside, below }

    package enum Pins: String {
        case automatic, separate, menu
    }
}

/// Keep tab and URL observation local: the tab list need not redraw on navigation.
struct SidebarPageActions: View {
    @ChromeObserved var store: TabStore
    @ObservedObject private var changes = SiteChanges.shared
    @Environment(\.accessibilityReduceMotion) private var reduced

    @WindowSidebarWidth private var width

    @ScreenPref(SidebarToolPreferences.pinsKey) private var layoutName = SidebarToolPreferences.Pins.automatic.rawValue
    @ScreenPref(SidebarToolPreferences.popupKey) private var placement = SidebarToolPreferences.Placement.standard.rawValue

    static func inlineWidth(pins: Int, width: CGFloat, target: CGFloat,
                            layout: SidebarToolPreferences.Pins = .automatic) -> CGFloat {
        guard layout == .automatic, pins > 0 else { return 0 }
        let needed = CGFloat(pins) * target + Look.inset
        return width - needed >= SidebarWidth.minimum ? needed : 0
    }

    var body: some View {
        let host = ExtensionHost.host(for: store.profileID)
        let mode = SidebarToolPreferences.Pins(rawValue: layoutName) ?? .automatic
        let pins = mode == .menu ? [] : host.pinned(private: store.isPrivate)
        let quiet = reduced || Motion.reduced
        let reserved = Self.inlineWidth(pins: pins.count, width: width, target: MainToolbar.groupHeight, layout: mode)
        let layout = reserved > 0 ? AnyLayout(HStackLayout(spacing: Look.inset))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: Look.inset))
        layout {
            if let tab = store.active {
                SidebarPageTools(store: store, tab: tab).id(tab.id)
            }
            if !pins.isEmpty {
                HStack(spacing: 0) {
                    ForEach(pins, id: \.uniqueIdentifier) { context in
                        ExtensionGlyph(host: host, tab: store.active, context: context,
                                       reduced: quiet, target: MainToolbar.groupHeight)
                    }
                }
                .fixedSize()
                .chromeGlass(.capsule)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Pinned Extensions")
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.extensionPlacement, SidebarToolPreferences.Placement(rawValue: placement) ?? .standard)
        .environment(\.extensionSidebarWidth, width)
        .animation(quiet ? nil : Look.quick, value: mode)
        .animation(quiet ? nil : Look.quick, value: pins.map(\.uniqueIdentifier))
    }
}

private struct SidebarPageTools: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    var body: some View {
        HStack(spacing: 0) {
            if let url = tab.currentURL, SiteBoosts.origin(url) != nil {
                ToolbarPageMenu(store: store, tab: tab, url: url)
                Spacer(minLength: 0)
                ToolbarLinkPill(store: store, tab: tab, copied: store.feedback.copiedURL == url.absoluteString) {
                    CleanLink.copy(url)
                    store.feedback.copied(url)
                    axAnnounce("Link copied.")
                    Toasts.show("Copied URL", in: store)
                }
                .background(Look.mac ? Color.clear : Look.controlFill, in: .capsule)
            }
            Spacer(minLength: 0)
            ToolbarExtensions(store: store, tab: tab)
        }
        .font(Look.headerIcon)
        .foregroundStyle(MacSurface.controlInk)
        .buttonStyle(.plain)
        .frame(height: MainToolbar.groupHeight)
        .padding(.horizontal, Look.mac ? 4 : 0)
    }
}
