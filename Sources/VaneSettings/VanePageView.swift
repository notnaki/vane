// The vane://settings page itself, built when its tab mounts (`VanePagesHooks.page`).
// It draws in its own hosting view, so the window's updates never reach it.
import AppKit
import SwiftUI
import vane

/// vane://settings in a tab: arc://settings' layout — the app's mark and the page title
/// across the top; a left nav whose selected row is Chromium's pill; the section in rounded
/// cards beside it — built from the Settings window's own panes and, for Extensions, the
/// extension manager's card grid.
struct VanePageView: View {
    @ObservedObject var session: VanePageSession
    @ObservedObject private var selection: SettingsSelection
    @ObservedObject private var manager = ProfileManager.shared
    let store: TabStore
    @Namespace private var pill

    init(session: VanePageSession, store: TabStore) {
        self.session = session
        self.store = store
        _selection = ObservedObject(wrappedValue: session.selection)
    }

    private var profile: Profile { VanePages.profile(selection.profileID, fallback: store.profileID) }
    private var section: VaneSettingsSection { session.section }

    var body: some View {
        VanePageShell(title: "Settings") {
            ForEach(VaneSettingsSection.navigable) { item in
                VanePageNavRow(item.title, icon: item.icon, selected: item == section, namespace: pill) { show(item) }
            }
        } content: {
            content
        }
        .font(Look.text)
        .defaultAppStorage(.vane)
        .controlSize(.regular)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.windowBackground)
        .vaneMotionPolicy()
    }

    private func show(_ item: VaneSettingsSection) {
        Motion.animate(Look.quick) { selection.id = item.rawValue }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Look.inset) {
                Text(section.title).font(VanePageLayout.sectionFont).foregroundStyle(Look.inkPrimary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Look.inset)
                if section.perProfile { profileMenu }
            }
            .frame(minHeight: VanePageLayout.chipHeight)
            .vanePageColumn()
            .padding(.top, Look.inset)
            Group {
                switch section {
                // Each owns its scrolling, as it does in the Settings window.
                case .passwords: pane
                case .extensions: extensions
                default: ScrollView { pane }
                }
            }
            .id(section)
            .transition(.opacity)
            // PrivacyPane falls back to the active profile for an unknown id, the header to
            // this window's: keep them on the same, resolved profile (e.g. after a profile is
            // deleted).
            .task(id: profile.id) { if selection.profileID != profile.id { selection.profileID = profile.id } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(Motion.reduced ? nil : Look.quick, value: section)
    }

    @ViewBuilder private var pane: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch section {
            case .passwords:
                PasswordsHooks.pane(profile.id)
                    // Leaving the section, the tab or the window is this page's "closing
                    // Settings": the list locks, so coming back asks again.
                    .onDisappear { PasswordsHooks.lockPane() }
            case .search: SettingsHooks.searchPane(selection)
            default: SettingsHooks.privacyPane(selection)
            }
        }
        .toggleStyle(SettingsToggleStyle())
        .vanePageColumn()
        .padding(.bottom, 24)
    }

    /// Only a profile whose extensions are already running is managed here: creating a host
    /// starts every enabled extension against that profile's data, which picking a name in
    /// a menu must not do.
    @ViewBuilder private var extensions: some View {
        if let host = ExtensionHost.running(for: profile.id) {
            ExtensionHooks.managementPage(host, { store.openBeside(URL(string: "https://chromewebstore.google.com/")!, focus: true) },
                                          $session.pendingExtension)
                .id(profile.id)
        } else {
            VanePageCard {
                Text("Extensions for \(profile.name) start when a window uses this profile. Open one of its Spaces to manage them.")
                    .foregroundStyle(Look.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(VanePageLayout.cardPadding)
            }
            .vanePageColumn()
            .padding(.top, Look.inset)
        }
    }

    // MARK: the profile menu

    /// Every saved profile, Spaces or none, as Chromium's chip. Choosing one changes this
    /// tab only.
    private var profileMenu: some View {
        Menu {
            ForEach(manager.profiles) { p in
                Button {
                    Motion.animate(Look.quick) { selection.profileID = p.id }
                } label: {
                    if p.id == profile.id { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Circle().fill(Color(hex: profile.colorHex) ?? Color.accentColor)
                    .frame(width: 14, height: 14)
                    .overlay {
                        Text(profile.name.prefix(1).uppercased()).font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)
                Text(profile.name).foregroundStyle(Look.inkPrimary).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Look.inkSecondary).accessibilityHidden(true)
            }
            .font(Look.small)
            .padding(.horizontal, 10)
            .frame(height: VanePageLayout.chipHeight)
            .background(Look.ink(0.05), in: Capsule())
            .overlay { Capsule().strokeBorder(Look.ink(0.16), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(PageHoverStyle(outset: 0, radius: VanePageLayout.chipHeight / 2))
        .fixedSize()
        .accessibilityLabel("Profile: \(profile.name)")
        .help("Show this page for another profile. Only this tab changes.")
    }
}

/// The page's frame: header row, nav, content.
struct VanePageShell<Nav: View, Content: View>: View {
    let title: String
    @ViewBuilder let nav: Nav
    @ViewBuilder let content: Content

    init(title: String, @ViewBuilder nav: () -> Nav, @ViewBuilder content: () -> Content) {
        self.title = title
        self.nav = nav()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text(title).font(VanePageLayout.titleFont).foregroundStyle(Look.inkPrimary)
                    .lineLimit(1).accessibilityAddTraits(.isHeader)
            }
            .padding(.leading, VanePageLayout.navLeading - 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: VanePageLayout.headerHeight)
            HStack(alignment: .top, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) { nav }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, Look.inset)
                }
                .scrollIndicators(.never)
                .frame(width: VanePageLayout.navWidth)
                content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
    }
}

/// A nav row. The selected one wears Chromium's pill — flush with the page's edge, round
/// on the right, in the accent — which slides to the next selection.
struct VanePageNavRow: View {
    let title: String
    let icon: String
    var selected = false
    let namespace: Namespace.ID
    let action: () -> Void
    @State private var hovered = false

    init(_ title: String, icon: String, selected: Bool = false,
         namespace: Namespace.ID, action: @escaping () -> Void) {
        self.title = title
        self.icon = icon
        self.selected = selected
        self.namespace = namespace
        self.action = action
    }

    private var shape: UnevenRoundedRectangle {
        let radius = VanePageLayout.navRow / 2
        return UnevenRoundedRectangle(topLeadingRadius: 0, bottomLeadingRadius: 0,
                                      bottomTrailingRadius: radius, topTrailingRadius: radius,
                                      style: .continuous)
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon).font(.system(size: 14)).frame(width: 20)
                    .accessibilityHidden(true)
                Text(title).font(VanePageLayout.navFont).lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(selected ? AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor))
                                      : AnyShapeStyle(Look.inkPrimary))
            .padding(.leading, VanePageLayout.navLeading)
            .padding(.trailing, 12)
            .frame(height: VanePageLayout.navRow)
            .background {
                if selected {
                    shape.fill(Color.accentColor).matchedGeometryEffect(id: "pill", in: namespace)
                } else if hovered {
                    shape.fill(Look.hovered)
                }
            }
            .padding(.trailing, 12)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(Motion.reduced ? nil : Look.quick, value: hovered)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}
