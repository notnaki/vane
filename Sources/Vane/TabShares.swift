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

    /// Bring a page up to date with whether it is shared: concealed rather than hidden in
    /// its card, and drawing even in a window that is covered or on another Space — WebKit
    /// stops painting an occluded window's pages otherwise. respondsToSelector-guarded SPI;
    /// without it, a shared tab in a covered window repeats its last frame until uncovered.
    /// A share whose tab has no page any more still lets go of a parked profile's page.
    private func refresh(_ page: WKWebView?) {
        if let page {
            WebHost.refreshConcealment(page)
            VaneSetBooleanPreference(page, NSSelectorFromString("_setWindowOcclusionDetectionEnabled:"), !paints(page))
        }
        BrowserWindowHost.refreshParkedShares()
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

    /// Republishes the session list, for views that must look again though no share changed:
    /// a parked page let go of when its window closed is `OffscreenPages`' to mount.
    func touch() { sessions = sessions }

    /// Being shared or holding a share: never suspended, and kept in the window.
    package func busy(_ tabID: UUID) -> Bool {
        sessions.contains { $0.source?.id == tabID || $0.requester?.id == tabID }
    }

    package func sharing(_ tabID: UUID) -> Session? {
        sessions.last { $0.source?.id == tabID }
    }

    /// Whether this page must keep drawing while it is out of sight. An `isHidden` page
    /// stops painting (WebKit treats it as not visible, measured), so a shared tab in the
    /// background is concealed instead: see `WebHost.conceal`.
    package func paints(_ web: WKWebView) -> Bool {
        sessions.contains { $0.source?.existingWeb === web }
    }

    fileprivate func isHidden(_ session: Session, on tab: UUID) -> Bool {
        hidden.contains("\(session.id.uuidString)/\(tab.uuidString)")
    }

    fileprivate func hide(_ session: Session, on tab: UUID) {
        hidden.insert("\(session.id.uuidString)/\(tab.uuidString)")
    }
}

extension WKWebView {
    /// Out of the user's sight: hidden, or concealed because it is being shared (see
    /// `WebHost.conceal`). Every "is this page on screen" question in Vane asks this rather
    /// than `isHiddenOrHasHiddenAncestor`, so a shared background page cannot put up a
    /// dialog, a chooser or a sheet over the tab you are actually looking at.
    package var isOutOfSight: Bool {
        isHiddenOrHasHiddenAncestor || (self as? LinkContextWebView)?.concealed == true
    }
}

// MARK: - Concealment

extension WebHost {
    /// Put a page out of sight. Normally that is `isHidden`; a page being shared instead
    /// stays unhidden at zero alpha and refuses the pointer, the keyboard and VoiceOver
    /// (`LinkContextWebView.concealed`). Measured on macOS 27: a hidden web view, or one in
    /// an ordered-out window, stops rendering altogether, while one at zero alpha under the
    /// page on screen keeps its full frame rate.
    ///
    /// A concealed page is kept behind everything it shares a host with, so nothing that goes
    /// by the order of views (a drag's destination, legacy tooltips) finds it over the page on
    /// screen; see also `LinkContextWebView.concealed`.
    static func conceal(_ page: WKWebView) {
        let paints = TabShares.shared.paints(page)
        (page as? LinkContextWebView)?.concealed = paints
        let alpha: CGFloat = paints ? 0 : 1
        if page.alphaValue != alpha { page.alphaValue = alpha }
        if page.isHidden == paints { page.isHidden = !paints }
        if paints { sendBack(page) }
    }

    /// Put a page on screen.
    static func reveal(_ page: WKWebView) {
        (page as? LinkContextWebView)?.concealed = false
        if page.alphaValue != 1 { page.alphaValue = 1 }
        if page.isHidden { page.isHidden = false }
    }

    /// Concealed pages first (at the back), everything else in its own order. Through the
    /// `subviews` setter, which reorders views it keeps without taking them out of the window
    /// (a web view out of its window stops its media).
    private static func sendBack(_ page: WKWebView) {
        guard let host = page.superview, let index = host.subviews.firstIndex(of: page) else { return }
        let concealed = { (view: NSView) in (view as? LinkContextWebView)?.concealed == true }
        guard host.subviews[..<index].contains(where: { !concealed($0) && !$0.isHidden }) else { return }
        let views = host.subviews
        host.subviews = views.filter(concealed) + views.filter { !concealed($0) }
    }

    /// A share started or stopped: bring the page's concealment up to date wherever it is.
    /// A page in no host at all is `OffscreenPages`' to mount; one in a parked profile's
    /// `SharePark` is the park's. One left behind elsewhere (a call window's page put back in
    /// the window's root view after its panel went) is concealed while shared, hidden after.
    static func refreshConcealment(_ page: WKWebView) {
        guard let host = page.superview as? WebHost else {
            if page.superview != nil, !(page.superview is SharePark),
               (page as? LinkContextWebView)?.concealed == true || page.alphaValue == 0 { conceal(page) }
            return
        }
        if host.offscreen { host.applyOffscreen() }
        else if host.web !== page { conceal(page) }
    }
}

// MARK: - The bar

/// Chrome's sharing bar, as a pill at the top of the page where Chrome puts it: on the shared
/// tab "Sharing this tab to …", on the tab that asked "Sharing … with this tab", and on every
/// other tab, when the site asked for surface switching, "Share this tab instead". One per
/// pane in a split.
struct TabShareBar: View {
    private var shares: TabShares { .shared }
    let tab: Tab
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Only tabs the share could have picked from: the same profile, private with private.
    /// With two shares at once, the one this tab is shown in, then the one it asked for.
    private var session: TabShares.Session? {
        let mine = shares.sessions.filter {
            $0.requester?.profileID == tab.profileID && $0.requester?.isPrivate == tab.isPrivate
                && $0.source != nil && !shares.isHidden($0, on: tab.id)
        }
        return mine.last { $0.source === tab } ?? mine.last { $0.requester === tab } ?? mine.last
    }

    var body: some View {
        let session = self.session
        ZStack {
            if let session, let source = session.source {
                let isSource = source === tab
                let isRequester = session.requester === tab
                HStack(spacing: Look.pillGlyphGap) {
                    Image(systemName: "rectangle.inset.filled.and.person.filled")
                        .font(Look.caption).foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    TabShareBarTitle(source: source, site: session.site, isSource: isSource, isRequester: isRequester)
                    if !isSource && !isRequester && session.surfaceSwitching,
                       let requester = session.requester, TabShares.shareable(tab, for: requester) {
                        pillButton("Share this tab instead", help: "Show this tab to \(session.site) instead") {
                            TabShares.shareInstead(session, tab)
                        }
                    }
                    pillButton("Stop sharing", help: "Stop sharing with \(session.site)", strong: true) {
                        TabShares.stop(session)
                    }
                    pillButton("Hide", help: "Hide this bar") { shares.hide(session, on: tab.id) }
                }
                .padding(.leading, Look.rowInset).padding(.trailing, 5).padding(.vertical, 5)
                .background(Look.panelFill, in: .capsule)
                .overlay { Capsule().strokeBorder(Color(nsColor: .separatorColor)) }
                .padding(.top, Look.inset).padding(.horizontal, Look.inset)
                .accessibilityElement(children: .contain)
                .id(session.id)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: session?.id)
    }

    private func pillButton(_ title: String, help: String, strong: Bool = false,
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

/// The bar's words. Its own view, watching the shared tab, so a title the page changes
/// mid-share is the one the bar says.
private struct TabShareBarTitle: View {
    @ObservedObject var source: Tab
    let site: String
    let isSource: Bool
    let isRequester: Bool

    var body: some View {
        Text(isSource ? "Sharing this tab to \(site)"
             : isRequester ? "Sharing “\(source.title)” with this tab"
             : "Sharing “\(source.title)” to \(site)")
            .font(Look.caption).lineLimit(1).truncationMode(.middle)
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

// MARK: - A parked profile's shared page

/// Where a shared page waits while its profile is parked behind another in the same window
/// (`BrowserWindowHost`). A parked profile's interface is hidden, and a hidden page stops
/// drawing. Unhiding the whole profile would bring its rows' hover, tooltips, key loop and
/// other pages back with it; so only the shared page moves here, concealed
/// (`WebHost.conceal`), and goes back to the host it came from when the profile returns or
/// the share ends — the way `CallPopout` lends a page to its window.
@MainActor final class SharePark: NSView {
    fileprivate struct Loan {
        let page: WKWebView
        weak var origin: WebHost?
    }
    fileprivate var loans: [Loan] = []

    var pages: [WKWebView] { loans.map(\.page) }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }

    /// Pages here are not a hidden card's to take: see `WebHost.show`. A park whose window
    /// has gone holds nothing.
    static func holds(_ page: WKWebView) -> Bool { (page.superview as? SharePark)?.window != nil }

    /// A card on screen — the tab's other window (SharedTabs) — takes the page: the loan is
    /// forgotten, and the page goes where that card puts it.
    static func release(_ page: WKWebView) {
        guard let park = page.superview as? SharePark else { return }
        park.loans.removeAll { $0.page === page }
    }

    /// The window is closing: every page goes, to be mounted by whichever window still has
    /// its tab.
    func releaseAll() {
        let pages = loans.map(\.page)
        loans = []
        for page in pages where page.superview === self { page.removeFromSuperview() }
        if !pages.isEmpty { TabShares.shared.touch() }
    }

    func park(_ page: WKWebView) {
        guard page.superview !== self else { return }
        if let window = page.window, let holder = window.firstResponder as? NSView, holder.isDescendant(of: page) {
            window.makeFirstResponder(nil)
        }
        let origin = page.superview as? WebHost
        let size = page.frame.size
        // Moving a view does not clear WebHost's strong cache: release the host's hold, as
        // CallPopout does, and give the page back through `restoreCallPage`.
        if let origin { origin.remove(page) } else { page.removeFromSuperview() }
        // Its size stays what it was, so the share's picture does not change shape.
        page.frame = NSRect(origin: .zero, size: size)
        page.autoresizingMask = []
        addSubview(page)
        WebHost.conceal(page)
        loans.append(Loan(page: page, origin: origin))
    }

    /// Give back every page `keep` no longer wants here.
    func reconcile(keep: (WKWebView) -> Bool) {
        for loan in loans where !keep(loan.page) { giveBack(loan.page) }
    }

    func giveBack(_ page: WKWebView) {
        guard let index = loans.firstIndex(where: { $0.page === page }) else { return }
        let loan = loans.remove(at: index)
        // Taken away already: a close or a suspension.
        guard page.superview === self else { return }
        page.removeFromSuperview()
        if let origin = loan.origin, origin.window != nil {
            origin.restoreCallPage(page)
        } else {
            // Its host is gone; the card mounts it again when it next draws the tab.
            WebHost.reveal(page)
        }
    }
}
