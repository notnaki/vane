import AppKit
import Combine
import SwiftUI

// MARK: - Addresses

/// The settings sections a vane://settings tab can show, in Chromium's nav order. Two are
/// Arc's arc://settings/clearBrowserData and its site-data page: Privacy and Security with
/// that dialog already open over it.
package enum VaneSettingsSection: String, CaseIterable, Identifiable, Sendable {
    case passwords, privacy, search, extensions, clearBrowserData, siteData

    package var id: String { rawValue }
    /// The sections with a row of their own in the page's left nav.
    package static let navigable: [VaneSettingsSection] = [.passwords, .privacy, .search, .extensions]
    /// The pane that draws it.
    package var pane: VaneSettingsSection { self == .clearBrowserData || self == .siteData ? .privacy : self }
    package var privacyRequest: SettingsSelection.PrivacyRequest? {
        switch self {
        case .clearBrowserData: .clearData
        case .siteData: .websiteData
        default: nil
        }
    }
    /// Chromium's names, in its sentence case.
    package var title: String {
        switch self {
        case .passwords: "Passwords"
        case .privacy, .clearBrowserData, .siteData: "Privacy and security"
        case .search: "Search engine"
        case .extensions: "Extensions"
        }
    }
    package var icon: String {
        switch self {
        case .passwords: "key.fill"
        case .privacy, .clearBrowserData, .siteData: "lock.fill"
        case .search: "magnifyingglass"
        case .extensions: "puzzlepiece.extension"
        }
    }
    /// Search preferences are app-wide; every other section belongs to one profile.
    package var perProfile: Bool { pane != .search }

    nonisolated init?(path: String) {
        let match = Self.allCases.first { $0.rawValue.lowercased() == path.lowercased() }
        guard let match else { return nil }
        self = match
    }
}

/// vane://settings[/section]: Vane's own page, in an ordinary tab. vane://extensions is an
/// alias of vane://settings/extensions, for typed addresses and tabs saved before it was a
/// section. Like an Easel it is drawn natively and never reaches WebKit or the history
/// database. Unlike an Easel's, the address carries no profile: which profile's data the
/// page shows is chosen in the page and lives only as long as the tab does.
package enum VanePage: Equatable, Sendable {
    case settings(VaneSettingsSection)

    package nonisolated static let extensions = VanePage.settings(.extensions)
    var section: VaneSettingsSection { switch self { case .settings(let section): section } }

    /// Strict, like `EaselAddress`: no credentials, port, query or fragment, and at most one
    /// path component. An unknown settings section opens the first one, as Chromium does.
    package nonisolated init?(_ url: URL?) {
        guard let url, url.scheme?.lowercased() == "vane",
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }
        switch url.host?.lowercased() {
        case "settings"?:
            guard parts.count <= 1 else { return nil }
            self = .settings(parts.first.flatMap(VaneSettingsSection.init(path:)) ?? .passwords)
        case "extensions"?:
            guard parts.isEmpty else { return nil }
            self = .settings(.extensions)
        default: return nil
        }
    }

    package var url: URL { URL(string: "vane://settings/\(section.pane.rawValue)")! }
    var title: String { "Settings" }
    var icon: String { "gearshape" }

    /// Who is asking. Typed addresses, the command bar, menus, Settings and Vane's own saved
    /// session are `.app`; anything a page can put a URL into — a link, a redirect, a
    /// `window.open`, a dragged or context-menu link, an extension — is `.web`.
    package enum Origin: Sendable { case app, web }
    package enum Route: Equatable, Sendable {
        case page(VanePage)
        /// An internal page the asker may not open. Dropped without loading anything.
        case refuse
        case notInternal
    }

    package nonisolated static func route(_ url: URL, from origin: Origin) -> Route {
        guard let page = VanePage(url) else { return .notInternal }
        return origin == .app ? .page(page) : .refuse
    }

    /// What the command bar offers for `vane://` and for the sections' names.
    package static let catalog: [(title: String, page: VanePage)] = [
        ("Passwords", .settings(.passwords)),
        ("Privacy and Security", .settings(.privacy)),
        ("Search Engines", .settings(.search)),
        ("Extensions", .extensions),
    ]

    /// Pages a command bar action already reaches by name: "Manage Extensions" opens
    /// vane://settings/extensions, so typing "extensions" lists that action and not a second row
    /// going to the same place.
    static let reachedByCommand: [VanePage] = [.extensions]

    /// The catalog rows the command bar ranks for `typed`. A page an action covers stays in
    /// the list only while the query is an address — `vane://` lists every page.
    package static func catalog(for typed: String) -> [(title: String, page: VanePage)] {
        let address = typed.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("vane:")
        return catalog.filter { address || !reachedByCommand.contains($0.page) }
    }
}

// MARK: - The tab's model

/// What one internal-page tab is showing. `selection` is the Settings window's own model,
/// so the reused panes navigate exactly as they do there: Privacy's Passwords row sets
/// `selection.id`, and this tab follows.
@MainActor package final class VanePageSession: ObservableObject {
    package let selection = SettingsSelection()
    /// The extension a "Manage Extension…" opened this tab to show. The Extensions section
    /// takes it, so it reaches this tab and no other window's.
    @Published package var pendingExtension: String?

    init(_ page: VanePage, profileID: UUID) {
        selection.profileID = profileID
        show(page, profileID: nil)
    }

    func show(_ page: VanePage, profileID: UUID?) {
        if let profileID { selection.profileID = profileID }
        let section = page.section
        if selection.id != section.pane.rawValue { selection.id = section.pane.rawValue }
        selection.privacyRequest = section.privacyRequest
    }

    package var section: VaneSettingsSection { VaneSettingsSection(rawValue: selection.id).map(\.pane) ?? .passwords }
    var page: VanePage { .settings(section) }
    var url: URL { page.url }
}

// MARK: - Opening one

@MainActor package enum VanePages {
    /// Show `page` in this window's settings tab, or a new one, with `profileID`'s data.
    ///
    /// Always an ordinary browser window: `source` when it is one, else the frontmost, else
    /// a new window for the active profile. Never a private window or a Little Vane — an
    /// internal page shows and edits saved profile data, which a private window must not
    /// hold, so from there it opens in the ordinary window behind it. A profile that is
    /// not a saved one (the incognito profile) falls back to that window's own.
    @discardableResult
    package static func open(_ page: VanePage, profileID: UUID? = nil, from source: TabStore? = nil) -> Tab? {
        guard !AppLifecycle.shared.persistenceExitInProgress else { return nil }
        let store = source.flatMap { ordinary($0) ? $0 : nil } ?? frontmost
            ?? Windows.open(profile: ProfileManager.shared.active)
        let shown = profileID.flatMap { id in ProfileManager.shared.profiles.first { $0.id == id }?.id }
        // Only a Today row is reused: a pinned or favourite Settings row keeps its home section.
        let tab = store.tabs.first { $0.vanePage != nil && $0.kind == .today }
            ?? store.newBlankTab(focus: false)
        guard tab.routeVanePage(page, profileID: shown) else { return nil }
        store.libraryOpen = false
        store.palette = nil
        store.findOpen = false
        store.current = tab.id
        if let window = store.window, !window.isKeyWindow {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
        store.focusPage()
        return tab
    }

    private static func ordinary(_ store: TabStore) -> Bool {
        !store.isPrivate && !store.isLittle && !store.isParked && store.window != nil
    }

    private static var frontmost: TabStore? {
        let candidates = TabStore.all.filter(ordinary)
        return candidates.first { $0.window?.isKeyWindow == true } ?? candidates.last
    }

    /// The window a tab is in, for callers that only hold the tab.
    package static func store(of tab: Tab) -> TabStore? {
        TabStore.all.first { $0.window != nil && !$0.isParked && $0.everyTab.contains { $0 === tab } }
    }

    /// The Passwords lock counts activity in, and may prompt over, a window whose page is
    /// vane://settings/passwords — as it does for the Settings window.
    package static func showsPasswords(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        return TabStore.all.contains {
            $0.window === window && $0.active?.vanePage?.section == .passwords && $0.active?.suspended == false
        }
    }

    /// The profile a page should show when the choice is absent or no longer exists.
    package static func profile(_ id: UUID?, fallback: UUID) -> Profile {
        let profiles = ProfileManager.shared.profiles
        return profiles.first { $0.id == id } ?? profiles.first { $0.id == fallback } ?? ProfileManager.shared.active
    }
}

// MARK: - The page

/// A settings page in its own hosting view, as a web page is its own NSView. Drawn inline it
/// shared the window's one SwiftUI graph: every publish and layout of the window measured the
/// whole page, and every update of the page laid the window out again.
///
/// The root is set once and again only when what it is built from changes, so a window
/// update costs the page nothing. That is also why the page gets its window context here
/// rather than from the environment it is mounted in: the objects, and the Space's theme
/// the way a floating panel takes it. Appearance and the system's settings reach a hosting
/// view by themselves.
struct VanePageHost: NSViewRepresentable {
    let session: VanePageSession
    let store: TabStore
    let tab: Tab.ID
    /// In a split, where the pane's own click-to-focus is on the window's side of this view.
    var pane = false

    fileprivate struct Key: Equatable {
        let session: ObjectIdentifier, store: ObjectIdentifier, tab: Tab.ID, pane: Bool
    }
    final class Coordinator { fileprivate var shown: Key? }

    private var key: Key {
        Key(session: ObjectIdentifier(session), store: ObjectIdentifier(store), tab: tab, pane: pane)
    }

    private var root: AnyView {
        let store = store, tab = tab
        let page = VanePagesHooks.page(session, store)
        let focusing = pane
            ? AnyView(page.simultaneousGesture(TapGesture().onEnded { store.focusPane(tab) }))
            : AnyView(page)
        return AnyView(focusing
            .spaceChrome(store)
            .environmentObject(store)
            .environmentObject(ProfileManager.shared))
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NativeContentBoundaryAnchor {
        context.coordinator.shown = key
        let host = NativeContentBoundaryHostingView(rootView: root)
        // The page card is already clear of the title bar. A hosting view of its own would
        // inset its content for it a second time.
        host.safeAreaRegions = []
        return NativeContentBoundaryAnchor(host: host)
    }

    func updateNSView(_ view: NativeContentBoundaryAnchor, context: Context) {
        guard context.coordinator.shown != key else { return }
        context.coordinator.shown = key
        view.updateRoot { _ in root }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NativeContentBoundaryAnchor,
                      context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height,
              width.isFinite, height.isFinite else { return nil }
        return CGSize(width: max(0, width), height: max(0, height))
    }

    static func dismantleNSView(_ view: NativeContentBoundaryAnchor, coordinator: Coordinator) {
        view.dismantle()
    }
}

// MARK: - Chromium's page chrome

/// arc://settings and arc://extensions, measured off Arc's own pages (1.4px a point in the
/// reference shots): a 232pt nav of 34pt rows, the content a little under 60pt beyond it.
package enum VanePageLayout {
    package static let navWidth: CGFloat = 232
    package static let navRow: CGFloat = 34
    /// From the page's edge to a nav row's icon.
    package static let navLeading: CGFloat = 20
    /// From the nav to the search field and the section's cards, which line up.
    package static let contentInset: CGFloat = 48
    /// Chromium's 680px main column.
    package static let contentWidth: CGFloat = 680
    package static let headerHeight: CGFloat = 60
    package static let searchHeight: CGFloat = 36
    package static let chipHeight: CGFloat = 26
    package static let cardPadding: CGFloat = 14
    package static let titleFont = Font.system(size: 20, weight: .semibold)
    package static let navFont = Font.system(size: 13, weight: .medium)
    package static let sectionFont = Font.system(size: 15, weight: .regular)
}

extension View {
    /// The content column: in from the nav by `contentInset`, no wider than Chromium's.
    package func vanePageColumn() -> some View {
        frame(maxWidth: VanePageLayout.contentWidth, alignment: .leading)
            .padding(.leading, VanePageLayout.contentInset)
            .padding(.trailing, 24)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Chromium's search field: a wide capsule that rings in the accent while it has focus.
package struct VanePageSearchField: View {
    let prompt: String
    @Binding var text: String
    let focus: FocusState<Bool>.Binding
    var identifier: String?
    package init(prompt: String, text: Binding<String>, focus: FocusState<Bool>.Binding, identifier: String? = nil) {
        self.prompt = prompt; self._text = text; self.focus = focus; self.identifier = identifier
    }

    package var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Look.inkSecondary).accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain).font(Look.text)
                .focused(focus)
                .accessibilityLabel(prompt)
                .accessibilityIdentifier(identifier ?? "")
                .onExitCommand { text = "" }
            if !text.isEmpty {
                Button { text = ""; focus.wrappedValue = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Look.inkSecondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(PageHoverStyle()).accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: VanePageLayout.searchHeight)
        .background(Look.ink(0.05), in: Capsule())
        .overlay {
            Capsule().strokeBorder(focus.wrappedValue ? Color.accentColor : Look.ink(0.14),
                                   lineWidth: focus.wrappedValue ? 2 : 1)
        }
        .animation(Motion.reduced ? nil : Look.quick, value: focus.wrappedValue)
    }
}

/// A Chromium card: lifted from the page, rounded, with a hairline edge.
package struct VanePageCard<Content: View>: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @ViewBuilder let content: Content
    package init(@ViewBuilder content: () -> Content) { self.content = content() }
    package var body: some View {
        content
            .background(chromeTheme.cardFill, in: .rect(cornerRadius: Look.pageRadius - 2))
            .hairline(radius: Look.pageRadius - 2, Look.cardStroke)
    }
}

/// Chromium's outlined button — Details, Remove: a capsule with a hairline edge and the
/// accent's text.
package struct VanePageOutlineButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    package init() {}
    package func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(Look.small.weight(.medium))
            .foregroundStyle(enabled ? Color.accentColor : Look.inkDisabled)
            .padding(.horizontal, 14)
            .frame(height: 28)
            .modifier(PageHover(pressed: configuration.isPressed) { hovered, pressed in
                Capsule().fill(Color.accentColor.opacity(pressed ? 0.12 : hovered ? 0.05 : 0))
                    .overlay { Capsule().strokeBorder(Look.ink(hovered ? 0.24 : 0.18), lineWidth: 1) }
            })
            .contentShape(Capsule())
    }
}

/// Plain links, icon buttons and rows on settings pages: a quiet hover fill so they read as
/// clickable. `outset` grows the fill past the label without moving the layout; rows that
/// already span their card pass 0.
package struct PageHoverStyle: ButtonStyle {
    var outset: CGFloat
    var radius: CGFloat
    @Environment(\.isEnabled) private var enabled
    package init(outset: CGFloat = 4, radius: CGFloat = Look.chipRadius) { self.outset = outset; self.radius = radius }
    package func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .modifier(PageHover(pressed: configuration.isPressed) { hovered, pressed in
                RoundedRectangle(cornerRadius: radius)
                    .fill(Look.ink(pressed ? 0.10 : hovered ? 0.05 : 0))
                    .padding(-outset)
            })
            // A custom style drops `.plain`'s disabled dimming.
            .opacity(enabled ? 1 : Look.dimmed)
    }
}

private struct PageHover<Fill: View>: ViewModifier {
    let pressed: Bool
    @ViewBuilder let fill: (_ hovered: Bool, _ pressed: Bool) -> Fill
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    func body(content: Content) -> some View {
        content
            .background { fill(enabled && hovered, enabled && pressed) }
            .onHover { hovered = $0 }
            .onChange(of: enabled) { _, enabled in if !enabled { hovered = false } }
            .onDisappear { hovered = false }
            .animation(Motion.reduced ? nil : Look.quick, value: hovered)
    }
}
