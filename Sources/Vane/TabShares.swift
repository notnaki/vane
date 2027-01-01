import AppKit
import ExtensionResourceBridge
import SwiftUI
import WebKit

/// Tab sharing (Chrome's "Share this tab" for `getDisplayMedia`): which tabs are being
/// shared, with whom, and the controls for them. The capture itself — the page scripts,
/// the picker, the video and audio pipes — is `TabShareService` in VaneMedia; this is the
/// part the page card, the sidebar and the suspension rules have to read, so it lives here.
@MainActor @Observable package final class TabShares {
    package static let shared = TabShares()

    /// One `getDisplayMedia` call answered with a tab.
    package final class Session: Identifiable {
        package let id = UUID()
        /// The tab being shown to the site. "Share this tab instead" changes it, and the
        /// site's track carries on, as in Chrome.
        package fileprivate(set) weak var source: Tab?
        /// The tab whose page asked, and holds the track.
        package private(set) weak var requester: Tab?
        /// The requester's host, as the bar names it.
        package let site: String
        package let audio: Bool
        /// The site asked for `surfaceSwitching: "include"`, which is what puts "Share this
        /// tab instead" on the other tabs' bars in Chrome.
        package let surfaceSwitching: Bool
        package init(source: Tab, requester: Tab, site: String, audio: Bool, surfaceSwitching: Bool = false) {
            self.source = source; self.requester = requester; self.site = site; self.audio = audio
            self.surfaceSwitching = surfaceSwitching
        }
    }

    package private(set) var sessions: [Session] = []
    /// Bars the user put away with Hide, per session and tab.
    private var hidden: Set<String> = []

    /// Set by `TabShareService.install()`.
    package static var stop: (Session) -> Void = { _ in }
    package static var shareInstead: (Session, Tab) -> Void = { _, _ in }

    package func add(_ session: Session) {
        ShareStage.watch()
        sessions.append(session)
        refresh(session.source?.existingWeb)
    }

    package func remove(_ session: Session) {
        guard sessions.contains(where: { $0 === session }) else { return }
        sessions.removeAll { $0 === session }
        hidden = hidden.filter { !$0.hasPrefix(session.id.uuidString) }
        refresh(session.source?.existingWeb)
    }

    /// Point a live session at another tab. The old page goes back to being an ordinary
    /// hidden page; the new one keeps drawing while it is out of sight.
    package func retarget(_ session: Session, to tab: Tab) {
        let old = session.source?.existingWeb
        session.source = tab
        // `source` is not observed: publish the change through the list.
        sessions = sessions
        refresh(old)
        refresh(tab.existingWeb)
    }

    /// Bring a page up to date with whether it is shared: on a stage of its own rather than
    /// hidden in its card, and drawing even in a window that is covered or on another Space —
    /// WebKit stops painting an occluded window's pages otherwise. respondsToSelector-guarded
    /// SPI; without it, a shared tab in a covered window repeats its last frame until uncovered.
    /// So does the page an agent is using: a click's answer never comes from one that stopped painting.
    func refresh(_ page: WKWebView?) {
        if let page {
            VaneSetBooleanPreference(page, NSSelectorFromString("_setWindowOcclusionDetectionEnabled:"), !paints(page) && !AgentControlActivity.shared.uses(page))
            // WebKit looks again only when its window's occlusion changes: one covered before
            // the share began would otherwise go on drawing nothing.
            page.window.map { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: $0) }
        }
        ShareStage.reconcile()
    }

    /// The tabs a page may share: its own profile's, private only with private, never one
    /// behind a lock, and only real pages (no Vane page, easel or empty tab). The picker
    /// lists these, and "Share this tab instead" offers only these.
    package static func shareable(_ tab: Tab, for requester: Tab) -> Bool {
        guard shareableShape(tab, for: requester),
              let store = TabStore.all.first(where: { store in
                  store.tabs.contains { $0 === tab } || store.stashes.values.contains { $0.tabs.contains { $0 === tab } }
              }) else { return false }
        return !store.isTabLocked(tab.id)
    }

    /// `shareable` for a tab already known to be in `store`: the picker walks every store's
    /// tabs once per refresh rather than looking each one's store up.
    package static func shareable(_ tab: Tab, for requester: Tab, in store: TabStore) -> Bool {
        shareableShape(tab, for: requester) && !store.isTabLocked(tab.id)
    }

    private static func shareableShape(_ tab: Tab, for requester: Tab) -> Bool {
        tab.profileID == requester.profileID && tab.isPrivate == requester.isPrivate && !tab.tornDown
            && tab.easelSession == nil && tab.vanePage == nil && tab.currentURL != nil
    }

    /// Being shared or holding a share: never suspended, and kept in the window.
    package func busy(_ tabID: UUID) -> Bool {
        sessions.contains { $0.source?.id == tabID || $0.requester?.id == tabID }
    }

    package func sharing(_ tabID: UUID) -> Session? {
        sessions.last { $0.source?.id == tabID }
    }

    /// Whether this page must keep drawing while it is out of sight. An `isHidden` page
    /// stops painting (WebKit treats it as not visible, measured), so a shared tab in the
    /// background goes to a stage instead: see `ShareStage`.
    package func paints(_ web: WKWebView) -> Bool {
        sessions.contains { $0.source?.existingWeb === web }
    }

    /// The share a tab's bar is about, if it has one. Only tabs the share could have picked
    /// from: the same profile, private with private. With two shares at once, the one this tab
    /// is shown in, then the one it asked for.
    func bar(on tab: Tab) -> Session? {
        guard !sessions.isEmpty else { return nil }
        let mine = sessions.filter {
            $0.requester?.profileID == tab.profileID && $0.requester?.isPrivate == tab.isPrivate
                && $0.source != nil && !isHidden($0, on: tab.id)
        }
        return mine.last { $0.source === tab } ?? mine.last { $0.requester === tab } ?? mine.last
    }

    private func isHidden(_ session: Session, on tab: UUID) -> Bool {
        hidden.contains("\(session.id.uuidString)/\(tab.uuidString)")
    }

    func hide(_ session: Session, on tab: UUID) {
        hidden.insert("\(session.id.uuidString)/\(tab.uuidString)")
    }
}

extension WKWebView {
    /// Out of the user's sight: hidden, or on its stage because it is being shared (see
    /// `ShareStage`). Every "is this page on screen" question in Vane asks this rather
    /// than `isHiddenOrHasHiddenAncestor`, so a shared background page cannot put up a
    /// dialog, a chooser or a sheet over the tab you are actually looking at.
    package var isOutOfSight: Bool {
        isHiddenOrHasHiddenAncestor || window is ShareStage
    }
}

// MARK: - The stage

extension WebHost {
    /// Put a page out of sight. Normally that is `isHidden`; a page being shared has to go on
    /// drawing, so it goes to a stage of its own instead.
    static func conceal(_ page: WKWebView) {
        if TabShares.shared.paints(page) { ShareStage.lend(page); return }
        if !page.isHidden { page.isHidden = true }
    }

    /// Put a page on screen.
    static func reveal(_ page: WKWebView) {
        if page.isHidden { page.isHidden = false }
    }

    /// Whether a page put in this host now would be drawn where the user can see it.
    var onScreen: Bool {
        guard let window else { return false }
        return !offscreen && !isHiddenOrHasHiddenAncestor && !window.isMiniaturized && !ShareStage.appHidden
    }
}

/// Where a shared page draws while no window shows it: another tab in front, its profile
/// parked, its window minimised, Vane hidden. A hidden web view stops drawing, and so does a
/// window that is not on screen, so the page moves to a borderless window of its own beyond
/// the left edge of every display, whose picture is captured there (`TabShareCapture`). It
/// takes no pointer, no keys and no part in Vane's windows; nothing on it can be seen.
///
/// The page keeps the size it had, as Chrome's shared background tabs do, and goes back to the
/// host it came from when that shows it again or the share ends — the way `CallPopout` lends a
/// page to its window.
@MainActor package final class ShareStage: NSPanel {
    private static var stages: [ShareStage] = []
    /// ⌘H: every window but these is gone, though AppKit still calls their views visible.
    fileprivate private(set) static var appHidden = false
    /// Pages found off screen by the last periodic look, by nothing that said so.
    private static var missing = Set<ObjectIdentifier>()

    package let page: WKWebView
    /// Its light or dark is the page's here too (a Space can pin one, and a parked profile keeps
    /// its own): a window takes the app's otherwise.
    private weak var origin: WebHost? { didSet { appearanceSource = origin } }
    /// The origin was showing it: it takes the page back as soon as it is on screen again.
    /// Otherwise the page waits for its tab to be selected (`WebHost.show`).
    private var showing: Bool

    package static func holds(_ page: WKWebView) -> Bool { (page.window as? ShareStage)?.page === page }
    static func origin(of page: WKWebView) -> WebHost? { (page.window as? ShareStage)?.origin }

    static func lend(_ page: WKWebView, origin given: WebHost? = nil) {
        // In WebKit's own full-screen window it is on screen, and WebKit's to give back.
        guard !holds(page), !CallPopout.holds(page), page.fullscreenState == .notInFullscreen else { return }
        if let window = page.window, let holder = window.firstResponder as? NSView, holder.isDescendant(of: page) {
            window.makeFirstResponder(nil)
        }
        let origin = given ?? page.superview as? WebHost
        if let origin { Inspector.hideAttached(to: page, in: origin) }
        let stage = ShareStage(page, origin: origin, showing: origin?.web === page && origin?.offscreen == false)
        stages.append(stage)
        stage.orderFrontRegardless()
        // Straight from one window to the other: a page out of every window stops its media.
        if page.isHidden { page.isHidden = false }
        page.autoresizingMask = []
        page.frame = NSRect(origin: .zero, size: stage.frame.size)
        stage.contentView?.addSubview(page)
        // Moving a view does not clear WebHost's strong cache.
        origin?.remove(page)
    }

    /// `host` shows `page` now, or will once it is on screen itself.
    static func shown(_ page: WKWebView, by host: WebHost) {
        for stage in stages {
            if stage.page !== page { if stage.origin === host { stage.showing = false } }
            else if page.window === stage { stage.origin = host; stage.showing = true }
            else { stage.end() }
        }
    }

    /// Bring every shared page to where it belongs: on its stage while nothing shows it, back
    /// in its host once that is on screen, and off the stage when its share is over.
    /// `patient` waits for a second look before moving a page nobody said had gone.
    package static func reconcile(patient: Bool = false) {
        for stage in stages {
            let page = stage.page
            guard page.window === stage else { stage.end(); continue }   // taken: a card, a call window, a close
            if !TabShares.shared.paints(page) { stage.giveBack() }
            else if stage.showing, let origin = stage.origin, origin.onScreen { origin.show(page) }
            else {
                // Shared again while it waited here, hidden, for its last share's end (`giveBack`).
                WebHost.reveal(page)
                stage.place()
            }
        }
        var seen = Set<ObjectIdentifier>()
        for page in TabShares.shared.sessions.compactMap({ $0.source?.existingWeb }) where !holds(page) {
            let host = page.superview as? WebHost
            let there = page.window.map { $0.isVisible && !$0.isMiniaturized } == true
                && !page.isHiddenOrHasHiddenAncestor && !appHidden && host?.offscreen != true
            guard !there else { continue }
            if patient, !missing.contains(ObjectIdentifier(page)) { seen.insert(ObjectIdentifier(page)); continue }
            lend(page)
        }
        missing = seen
    }

    private static var watching: [any NSObjectProtocol] = []
    /// The things that take a window's pages off screen with no word to the pages themselves.
    fileprivate static func watch() {
        guard watching.isEmpty else { return }
        func on(_ name: Notification.Name, _ act: @escaping @MainActor () -> Void) {
            watching.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { act() }
            })
        }
        on(NSApplication.willHideNotification) { appHidden = true; reconcile() }
        on(NSApplication.willUnhideNotification) { appHidden = false; reconcile() }
        on(NSWindow.didMiniaturizeNotification) { reconcile() }
        on(NSWindow.didDeminiaturizeNotification) { reconcile() }
        on(NSApplication.didChangeScreenParametersNotification) { reconcile() }
        appHidden = (NSApp as NSApplication?)?.isHidden == true   // nil in model-only tests
    }

    private init(_ page: WKWebView, origin: WebHost?, showing: Bool) {
        self.page = page; self.origin = origin; self.showing = showing
        let was = page.frame.size, room = origin?.bounds.size ?? .zero
        let size = was.width >= 2 && was.height >= 2 ? was : room.width >= 2 && room.height >= 2 ? room : NSSize(width: 1280, height: 720)
        super.init(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        isExcludedFromWindowsMenu = true
        hidesOnDeactivate = false
        canHide = false
        hasShadow = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        backgroundColor = Look.pageGround
        let root = NSView(frame: NSRect(origin: .zero, size: size))
        root.wantsLayer = true
        contentView = root
        appearanceSource = origin
        place()
    }

    /// Clear of the displays as they are now, by more than any of them is wide.
    private func place() {
        let edge = NSScreen.screens.map(\.frame.minX).min() ?? 0
        let spot = NSPoint(x: edge - frame.width - 4000, y: 0)
        if frame.origin != spot { setFrameOrigin(spot) }
    }

    package override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
    package override var canBecomeKey: Bool { false }
    package override var canBecomeMain: Bool { false }
    package override func isAccessibilityElement() -> Bool { false }
    package override func accessibilityChildren() -> [Any]? { [] }

    private func end() {
        Self.stages.removeAll { $0 === self }
        orderOut(nil)
        close()
    }

    /// The share is over: the page is an ordinary one again, hidden in its host unless that is
    /// showing it. With its host gone it waits here, hidden, for `OffscreenPages` to mount it
    /// if it is still playing something — taking it out of every window would stop that.
    private func giveBack() {
        if let origin, origin.window != nil {
            WebHost.conceal(page)
            origin.restoreCallPage(page)
            end()
        } else {
            WebHost.conceal(page)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [self] in
                guard Self.stages.contains(where: { $0 === self }), !TabShares.shared.paints(page) else { return }
                if page.window === self { page.removeFromSuperview() }
                end()
            }
        }
    }
}

// MARK: - The bar

/// Chrome's sharing bar: a strip across the top of the page's card, with the page below it,
/// so it covers none of the page and is never in the shared picture. On the shared tab
/// "Sharing this tab to …", on the tab that asked "Sharing … with this tab", and on every
/// other tab, when the site asked for surface switching, "Share this tab instead". One per
/// pane in a split. The page takes its new size at once; only the strip fades.
struct TabShareBar: View {
    private var shares: TabShares { .shared }
    let tab: Tab
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let session = shares.bar(on: tab)
        ZStack {
            if let session, let source = session.source {
                let isSource = source === tab
                let isRequester = session.requester === tab
                HStack(spacing: Look.pillGlyphGap) {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(Look.caption).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    TabShareBarTitle(source: source, site: session.site, isSource: isSource, isRequester: isRequester)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !isSource && !isRequester && session.surfaceSwitching,
                       let requester = session.requester, TabShares.shareable(tab, for: requester) {
                        barButton("Share this tab instead", help: "Show this tab to \(session.site) instead") {
                            TabShares.shareInstead(session, tab)
                        }
                    }
                    barButton("Stop sharing", help: "Stop sharing with \(session.site)", strong: true) {
                        TabShares.stop(session)
                    }
                    barButton("Hide", help: "Hide this bar") { shares.hide(session, on: tab.id) }
                }
                .padding(.leading, Look.rowInset).padding(.trailing, Look.pillGlyphGap)
                .frame(height: Look.rowHeight)
                // In a shape: a bare fill spreads up into the title bar's safe area, over the
                // yellow line.
                .background(Look.panelFill, in: TabShareOutline.bar(under: shares.sharing(tab.id) != nil && !tab.developer))
                .overlay(alignment: .bottom) { Divider() }
                .accessibilityElement(children: .contain)
                .id(session.id)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session?.id)
    }

    private func barButton(_ title: String, help: String, strong: Bool = false,
                           action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain).font(Look.caption.weight(strong ? .semibold : .regular))
            .padding(.horizontal, Look.pillGlyphGap).padding(.vertical, 3)
            .background(Color.primary.opacity(strong ? 0.1 : 0.05), in: .capsule)
            .contentShape(.capsule)
            .fixedSize()
            .help(help)
    }
}

/// What floats at the top of the card — the find bar, an agent's pill — goes below the sharing
/// bar, not over its buttons.
struct BelowTabShareBar: ViewModifier {
    let tabs: [Tab]

    /// How far down the bars of the tabs on screen reach, under a developer bar and inside the
    /// yellow line where there are those.
    // ponytail: in a split every pane's bar counts, though one may be clear of the floating
    // controls, and a developer bar turned on mid-find is seen at the card's next update.
    static func clearance(over tabs: [Tab]) -> CGFloat {
        let shares = TabShares.shared
        return tabs.filter { shares.bar(on: $0) != nil }.map {
            Look.rowHeight * ($0.developer ? 2 : 1) + (shares.sharing($0.id) == nil ? 0 : TabShareOutline.width)
        }.max() ?? 0
    }

    func body(content: Content) -> some View {
        let clearance = Self.clearance(over: tabs)
        content.padding(.top, clearance)
            .animation(Motion.reduced ? nil : Look.quick, value: clearance)
    }
}

/// The bar's words. Its own view, watching the shared tab, so a title the page changes
/// mid-share is the one the bar says. On the shared tab it also says where a hovered link
/// goes: the status capsule would lie over the page being shared.
private struct TabShareBarTitle: View {
    @ObservedObject var source: Tab
    let site: String
    let isSource: Bool
    let isRequester: Bool

    var body: some View {
        Group {
            if isSource, let link = source.hoveredLink { LinkAddress(url: link.url) }
            else {
                Text(isSource ? "Sharing this tab to \(site)"
                     : isRequester ? "Sharing “\(source.title)” with this tab"
                     : "Sharing “\(source.title)” to \(site)")
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .font(Look.caption)
    }
}

/// The yellow line round the card of the tab being shared. The page sits inside it, clipped to
/// its inner edge, so the line is beside the shared picture and never in it.
package struct TabShareOutline: ViewModifier {
    nonisolated static let width: CGFloat = 3
    /// The page's own corners, where the line's inner edge turns.
    package nonisolated static var pageRadius: CGFloat { Look.pageRadius - width }
    let on: Bool

    /// A bar at the top of the card: its top corners follow the line's inner edge when it is
    /// right `under` the line, which square ones would cover.
    static func bar(under line: Bool) -> UnevenRoundedRectangle {
        let radius = line ? pageRadius : 0
        return UnevenRoundedRectangle(topLeadingRadius: radius, topTrailingRadius: radius)
    }

    package func body(content: Content) -> some View {
        content
            .padding(on ? Self.width : 0)
            .background {
                ZStack {
                    if on {
                        RoundedRectangle(cornerRadius: Look.pageRadius)
                            .strokeBorder(.yellow, lineWidth: Self.width)
                            .transition(.opacity)
                    }
                }
                .animation(Motion.reduced ? nil : Look.quick, value: on)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
    }
}

/// The same yellow line round the shared tab in the sidebar: its row, its split's row or its
/// favourite tile. In every row, so like the glyph it observes only the session list.
struct TabShareRowOutline: View {
    let tabs: [Tab.ID]
    let radius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sessions = TabShares.shared.sessions
        let on = !sessions.isEmpty && tabs.contains { TabShares.shared.sharing($0) != nil }
        ZStack {
            if on {
                RoundedRectangle(cornerRadius: radius)
                    .strokeBorder(.yellow, lineWidth: 2)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || BatterySaver.shared.isActive ? nil : Look.appear, value: on)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The sidebar's word for it: a glyph on the row of a tab being shared, beside the speaker.
/// It is in every row, so it holds no observed object: `TabShares` is `@Observable` and the
/// body reads only its session list, which changes when a share starts or stops. Reduce
/// Motion and Battery Saver are read when that happens, which is when they matter.
struct TabShareRowGlyph: View {
    /// A split's row speaks for every pane in it.
    let tabs: [Tab.ID]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sessions = TabShares.shared.sessions
        let session = sessions.isEmpty ? nil : tabs.lazy.compactMap { TabShares.shared.sharing($0) }.first
        ZStack {
            if let session {
                Image(systemName: "rectangle.inset.filled.and.person.filled")
                    .font(Look.rowGlyph)
                    .foregroundStyle(Color.accentColor)
                    .frame(width: Look.rowTarget, height: Look.rowTarget)
                    .vaneTooltip("Sharing this tab to \(session.site)")
                    .accessibilityLabel("Shared with \(session.site)")
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || BatterySaver.shared.isActive ? nil : Look.appear, value: session?.id)
    }
}
