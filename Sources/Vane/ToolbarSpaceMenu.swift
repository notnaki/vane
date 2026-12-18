import SwiftUI
import WebKit

enum ToolbarDensity: Equatable {
    case full, compact, menuOnly

    init(width: CGFloat, lights: Bool) {
        let room = width - (lights ? 120 : 0)
        self = room < 260 ? .menuOnly : room < 460 ? .compact : .full
    }
}

/// The leading toolbar keeps its Space control with the sidebar docked or closed.
/// An overlay preview covers the toolbar without resizing it, so reserve the slot.
enum ToolbarSpacePlacement: Equatable {
    case absent, reserved, visible

    init(leads: Bool, peeking: Bool, library: Bool) {
        if !leads { self = .absent }
        else if peeking && !library { self = .reserved }
        else { self = .visible }
    }
}

enum ToolbarSpaceSize: Equatable {
    case hidden, icon, counted

    init(width: CGFloat, lights: Bool) {
        let room = width - (lights ? 120 : 0)
        // In compact mode the navigation buttons move into the menu, leaving room for the icon.
        if room >= 660 { self = .counted }
        else { self = ToolbarDensity(width: width, lights: lights) == .menuOnly ? .hidden : .icon }
    }
}

struct SpaceTabCount: Equatable {
    let value: Int
    var label: String { value == 1 ? "1 Tab" : "\(value) Tabs" }

    @MainActor init(store: TabStore) {
        self.init(store.accessibleTabs.lazy.map(\.kind))
    }

    /// Favourites follow the profile, not the current Space.
    init(_ kinds: some Sequence<TabKind>) {
        value = kinds.reduce(0) { $0 + ($1 == .favourite ? 0 : 1) }
    }
}

struct ToolbarSpaceMenu: View {
    @ChromeObserved var store: TabStore
    let size: ToolbarSpaceSize
    let visible: Bool
    @ProfileChromeObserved private var profiles = ProfileManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduced

    @StateObject private var menu = ChromeMenuAnchor()

    private func showSpaces() {
        let items = store.strip.map { item in
            ChromeMenuItem(title: item.name, symbol: item.icon ?? "cloud",
                           checked: item.id == store.currentSpaceID) { [weak store, id = item.id] in
                guard let store, store.profileVisible, !store.isPrivate, id != store.currentSpaceID,
                      let space = store.strip.first(where: { $0.id == id }) else { return }
                store.selectSpace(space)
            }
        }
        menu.show(items, title: "Switch Space", showsPointer: true)
    }

    var body: some View {
        let space = store.currentSpace
        let name = store.isPrivate ? "Private" : space?.name ?? "Spaces"
        let count = visible ? SpaceTabCount(store: store).label : ""
        let title = "\(name) · \(count)"
        let label = HStack(spacing: 7) {
            SpaceIcon(store.isPrivate ? "lock.fill" : space?.icon ?? "cloud", filledCloud: true)
            if size == .counted {
                Rectangle().fill(Look.ink(0.25)).frame(width: 1, height: 15)
                Text(verbatim: count).monospacedDigit().contentTransition(.numericText())
            }
        }
        .font(Look.text.weight(.medium))
        .foregroundStyle(Look.inkPrimary)
        .padding(.horizontal, 10).frame(height: MainToolbar.groupHeight)
        .contentShape(Capsule())
        .animation(reduced || Motion.reduced ? nil : Look.quick, value: count)

        Group {
            if store.isPrivate {
                label.accessibilityElement(children: .ignore)
            } else {
                // A native borderless Menu reduces this composite label to its first
                // text run, hiding the tab count whenever the name is present.
                Button(action: showSpaces) { label }
                    .buttonStyle(TactileButtonStyle())
                    .background { ChromeMenuAnchorView(anchor: menu) }
                    .onDisappear { if menu.isPresented { ChromeMenu.shared.dismiss() } }
            }
        }
        .frame(height: MainToolbar.groupHeight)
        .chromeGlass(.capsule)
        .opacity(visible ? 1 : 0)
        .disabled(!visible)
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
        .onChange(of: visible) { if !visible && menu.isPresented { ChromeMenu.shared.dismiss() } }
        .accessibilityLabel("\(name), \(count)")
        .help(store.isPrivate ? title : "\(title) — Switch Space")
    }
}
