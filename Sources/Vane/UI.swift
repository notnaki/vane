import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import Combine

@MainActor extension Binding {
    /// A mounted, hidden profile must not present a late background result over the
    /// profile currently using the window. Preserve normal dismissal writes.
    func presented(when visible: Bool) -> Binding<Bool> where Value == Bool {
        Binding<Bool>(get: { visible && wrappedValue }, set: { wrappedValue = $0 })
    }

    func presented<Item>(when visible: Bool) -> Binding<Item?> where Value == Item? {
        Binding<Item?>(get: { visible ? wrappedValue : nil }, set: { wrappedValue = $0 })
    }
}

/// Speak something that otherwise only ever changes colour, appears silently, or lives in
/// an overlay VoiceOver has no reason to visit.
/// ponytail: NSAccessibility.post rather than SwiftUI's AccessibilityNotification — one
/// call, no availability dance, and it works from inside any of these views. Ceiling: it
/// is fire-and-forget, so there is no way to know whether it was actually spoken.
@MainActor package func axAnnounce(_ text: String) {
    NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                         userInfo: [.announcement: text,
                                    .priority: NSAccessibilityPriorityLevel.high.rawValue])
}

/// ponytail: `sizeThatFits` is the whole reason this is not a two-line representable. A
/// WKWebView turns its autoresizing mask into constraints, so its fitting size is whatever
/// it currently is — SwiftUI hands that same size back and the page keeps the width it had
/// when the sidebar was last shown. Returning the proposal says "I take whatever you give
/// me", which is what a page inside a card actually wants.
package struct WebView: NSViewRepresentable {
    @Environment(\.pageResizeLayout) private var resizeLayout
    @Environment(\.libraryNavigationPaintOwner) private var libraryPaintOwner
    let web: WKWebView
    /// Every page the window still has, so the host can tell a page that is merely not on
    /// screen from one whose tab has been closed. Only the card passes it — see `WebCard`
    /// and `WebHost.show`. Empty is "hold nothing but this page", which is what a host
    /// showing one page for its whole life wants.
    var live: [WKWebView] = []
    /// Out of the window's key loop and out of the accessibility tree: a page kept running
    /// off screen (see `OffscreenPages`) must not be Tab-able to or readable by VoiceOver.
    var offscreen = false
    var pane = false
    var tab: Tab?
    var store: TabStore?
    private var mayMount: Bool {
        if CallPopout.holds(web) { return false }
        guard let tab, let store else { return true }
        // A departing split root may update after its page has moved to the card.
        // It must not take that page back while its old native host is removed.
        return !tab.tornDown && !tab.suspended && !store.isTabLocked(tab.id) && store.ownsPage(tab)
            && (!pane || store.activeSplit?.contains(tab.id) == true)
    }

    package func makeNSView(context: Context) -> WebHost { WebHost(mayMount ? web : nil, offscreen: offscreen) }
    package func updateNSView(_ host: WebHost, context: Context) {
        if mayMount { host.show(web, keeping: live) } else { host.removePage() }
        host.offscreen = offscreen
        host.showsDebuggerPill = tab != nil && !offscreen
        host.libraryNavigationPaintOwner = libraryPaintOwner
        host.resizeLayout = resizeLayout
        host.resizeFraction = NSSize(width: 1, height: 1)
        if pane, let split = store?.activeSplit,
           let id = tab?.id, let index = split.tabs.firstIndex(of: id),
           split.weights.indices.contains(index) {
            let weight = CGFloat(split.weights[index])
            host.resizeFraction = NSSize(width: split.vertical ? 1 : weight,
                                         height: split.vertical ? weight : 1)
        }
        host.didUpdateResizeLayout()
    }
    package static func dismantleNSView(_ host: WebHost, coordinator: ()) {
        host.removePage()
    }
    package func sizeThatFits(_ proposal: ProposedViewSize, nsView: WebHost, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.frame.width,
               height: proposal.height ?? nsView.frame.height)
    }
}

/// A plain box whose only job is to hold whichever WKWebView the tab has *now* — and, for
/// the page card, every page it has shown before, hidden behind that one.
///
/// `Tab.suspend()` throws the web view away and puts a fresh one in its place, so a
/// representable that hands back the view it was made with and does nothing in
/// `updateNSView` leaves the dead one on screen — a blank page when you come back to a tab
/// that was suspended under memory pressure. The swap has to happen somewhere, and this is
/// the only place that sees both the old view and the new one.
///
/// The pages it keeps are why switching tabs no longer blinks. A WKWebView that has just
/// been put into a window paints a frame or two later, so a host that took the old page out
/// and put the new one in showed the card's own background in between — every switch, and
/// every Space switch. Keeping the page as a hidden subview and unhiding it makes coming
/// back to a tab a change of one flag on a layer that is already drawn. The first sight of
/// a page is still a fresh attach, and still arrives a frame late; there is nothing to
/// unhide that has never been shown.
package final class WebHost: NSView {
    var libraryNavigationPaintOwner: UUID?
    var resizeLayout = PageResizeLayout()
    var resizeFraction = NSSize(width: 1, height: 1)
    var pageLayoutDidResize: (() -> Void)?
    var pageResizeOwnershipWillChange: (() -> Void)?
    var pageResizeLayoutDidUpdate: (() -> Void)?
    var pageResizeLayoutNeedsUpdate: (() -> Bool)?
    private(set) var resizeLayoutRevision: UInt = 0
    private var resizeLayoutAckScheduled = false

    /// Same-size SwiftUI updates need an acknowledgment after native layout too.
    /// Schedule only this host's normal layout; never force the containing tree.
    func didUpdateResizeLayout() {
        resizeLayoutRevision &+= 1
        resizeLayoutAckScheduled = pageResizeLayoutNeedsUpdate?() == true
        if resizeLayoutAckScheduled { needsLayout = true }
    }

    package override func layout() {
        super.layout()
        guard resizeLayoutAckScheduled else { return }
        resizeLayoutAckScheduled = false
        guard pageResizeLayoutNeedsUpdate?() == true else { return }
        pageResizeLayoutDidUpdate?()
    }
    private(set) var web: WKWebView?
    /// Whether this host's page sits under `ExtensionDebuggerBanner`: a `TabPage` on
    /// screen. Only such a page may be driven; see `ExtensionDebuggerAPI.isShowing`.
    var showsDebuggerPill = false
    /// Kept running but not on screen. `isHidden` is the whole of it: a hidden view is out
    /// of the window's key loop and out of the accessibility tree, so an invisible page is
    /// neither Tab-able nor readable by VoiceOver, and it costs no compositing either.
    /// Measured: it does *not* stop the page's media, unlike taking the view out of the
    /// window, which is what the mini audio player is up against in the first place.
    var offscreen = false {
        didSet {
            if offscreen != oldValue {
                if offscreen { pageResizeOwnershipWillChange?() }
                isHidden = offscreen
            }
        }
    }

    /// `offscreen` at init and not only through the property, so a host is what it is from
    /// the moment it exists: `WebHost.cardHolds` is asked about a page in the same pass the
    /// host holding it was made, and an answer that depended on `updateNSView` having run
    /// yet would be a race.
    package init(_ web: WKWebView?, offscreen: Bool = false) {
        super.init(frame: .zero)
        wantsLayer = true
        self.offscreen = offscreen
        isHidden = offscreen
        if let web { show(web) }
    }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        pageResizeOwnershipWillChange?()
        if !offscreen, let web { PageResizeStyle.warm(web) }
    }

    package override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview !== superview { pageResizeOwnershipWillChange?() }
        super.viewWillMove(toSuperview: newSuperview)
    }

    package override func viewDidHide() {
        pageResizeOwnershipWillChange?()
        super.viewDidHide()
    }

    package override func willRemoveSubview(_ subview: NSView) {
        if subview === web { pageResizeOwnershipWillChange?() }
        super.willRemoveSubview(subview)
    }

    /// The window resizes its chrome and back to rebuild the key-view loop after a
    /// live resize. That is not a viewport change: the page keeps its frame, and
    /// takes the last one asked of it (normally the one it has) once that is over.
    private var heldFrame: NSRect?

    private func holdsFrame(_ change: (inout NSRect) -> Void) -> Bool {
        guard let window = window as? VaneWindow, window.isRebuildingKeyViewLoop else { return false }
        if heldFrame == nil { heldFrame = frame; window.heldPageHosts.append(self) }
        heldFrame.map { var next = $0; change(&next); heldFrame = next }
        return true
    }

    func applyHeldFrame() {
        guard let held = heldFrame else { return }
        heldFrame = nil
        if held != frame { frame = held }
    }

    package override func setFrameOrigin(_ newOrigin: NSPoint) {
        if !holdsFrame({ $0.origin = newOrigin }) { super.setFrameOrigin(newOrigin) }
    }

    package override func setFrameSize(_ newSize: NSSize) {
        guard !holdsFrame({ $0.size = newSize }) else { return }
        let previous = frame.size
        let wasEmpty = frame.width <= 0 || frame.height <= 0
        // Sidebar/split drags have no native window proposal. Reactivate the
        // automatic hints before ordinary autoresizing, including after a window
        // drag cleared them. Prepared pages have their native mask suspended.
        if !wasEmpty, !offscreen, window != nil, let web, web.superview === self,
           !web.isHiddenOrHasHiddenAncestor,
           (newSize.width != previous.width && web.autoresizingMask.contains(.width)
            || newSize.height != previous.height && web.autoresizingMask.contains(.height)) {
            let mask = web.autoresizingMask
            let next = NSSize(width: web.frame.width + (mask.contains(.width) ? newSize.width - previous.width : 0),
                              height: web.frame.height + (mask.contains(.height) ? newSize.height - previous.height : 0))
            PageResizeStyle.prepare(web, nextSize: next)
        }
        super.setFrameSize(newSize)
        if previous != newSize {
            resizeLayoutAckScheduled = false
            pageLayoutDidResize?()
        }
        if wasEmpty, !offscreen, let web { PageResizeStyle.warm(web) }
    }

    /// A resize owner handing the page back to autoresizing absorbs sub-point edge error.
    /// AppKit pixel-snaps an autoresized page while an animation gives its host fractional
    /// widths; an owner that captured the page then restores that offset as if intended,
    /// and autoresizing keeps it for the page's life. Whole-point insets are deliberate
    /// and stay, as does a docked inspector's split (a visible WKWebView sibling).
    func reseat(_ page: WKWebView) {
        guard page === web, page.superview === self, !page.autoresizingMask.isEmpty,
              subviews.allSatisfy({ $0 === page || !($0 is WKWebView) || $0.isHidden }) else { return }
        func snap(_ value: CGFloat, to edge: CGFloat) -> CGFloat { abs(value - edge) < 1 ? edge : value }
        let frame = page.frame
        let minX = snap(frame.minX, to: bounds.minX), maxX = snap(frame.maxX, to: bounds.maxX)
        let minY = snap(frame.minY, to: bounds.minY), maxY = snap(frame.maxY, to: bounds.maxY)
        let snapped = NSRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        if snapped != frame { page.frame = snapped }
    }

    package func removePage() {
        pageResizeOwnershipWillChange?()
        for page in recent {
            Inspector.hideAttached(to: page, in: self)
            if page.superview === self { page.removeFromSuperview() }
        }
        web = nil
        recent.removeAll()
    }

    /// Release both ownership edges immediately when a tab closes or suspends.
    /// Removing only the subview leaves the page in `recent` until another render.
    func remove(_ page: WKWebView) {
        Inspector.hideAttached(to: page, in: self)
        if page.superview === self { page.removeFromSuperview() }
        recent.removeAll { $0 === page }
        if web === page { web = nil }
    }

    /// Whether the page card is already holding this page — showing it, or keeping it hidden
    /// for the switch back. A view has one superview, so anything else that wants to hang a
    /// page in the window has to ask first: see `OffscreenPages`. A page in some host that is
    /// not the card's, or in no host at all, is free.
    static func cardHolds(_ web: WKWebView) -> Bool {
        guard let host = web.superview as? WebHost else { return web.superview != nil }
        return !host.offscreen
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a nib") }

    /// The ground the page sits on — the box's own colour behind the pages, and the colour
    /// each page itself wears until it has painted. A WKWebView draws WebKit's own white
    /// from the moment it is in a window until the page's first paint, so on a dark Space
    /// every load and every first sight of a tab was a flash of headlights.
    ///
    /// `_setBackgroundColor:` is the fill of the view's *backing layer*, which is what shows
    /// before the page has drawn; `underPageBackgroundColor` is the public colour the page
    /// rubber-bands onto. Neither touches a page that paints a background of its own, which
    /// is the whole difference from turning `drawsBackground` off: that was measured to
    /// leave text/plain, view-source, JSON and bare HTML — every page that declares no
    /// background — transparent, so their black text sat on the dark ground and could not
    /// be read.
    ///
    /// ponytail: `updateLayer` rather than a colour set where the view is made — AppKit
    /// calls it in the view's own appearance and calls it again when that changes, so the
    /// grey resolves against the window's Space rather than against `NSApp`, and a Space
    /// pinned to dark on a light system is right without anyone watching for it.
    /// `_setBackgroundColor:` is SPI, so it is respondsToSelector-guarded like `_inspector`
    /// in Develop.swift, and it must be `perform` — measured on macOS 26, KVC on
    /// "backgroundColor" does not reach it. A WebKit that drops it leaves the public half
    /// doing the work alone.
    package override var wantsUpdateLayer: Bool { true }
    package override func updateLayer() {
        layer?.backgroundColor = Look.pageGround.cgColor
        recent.filter { $0.superview === self }.forEach(ground)
    }

    private func ground(_ web: WKWebView) {
        var colour = Look.pageGround
        effectiveAppearance.performAsCurrentDrawingAppearance {
            colour = colour.usingColorSpace(.sRGB) ?? colour
        }
        if web.responds(to: Selector(("_setBackgroundColor:"))) {
            web.perform(Selector(("_setBackgroundColor:")), with: colour)
        }
        web.underPageBackgroundColor = colour
    }

    /// How many pages the card may hold. Pinned and favourite tabs are never suspended, so
    /// without a ceiling a strip of twenty pinned tabs would leave twenty live web views —
    /// and twenty tile stores — in the window for as long as it is open. Four is more than
    /// a switch back and forth ever reaches for, and every one of them is a WebContent
    /// process competing with the page actually being loaded for CPU and memory bandwidth.
    /// ponytail: a count, not a size or an age. Ceiling: the fifth-oldest page is let go of
    /// and comes back with the one-frame blink this whole thing is about, which is the right
    /// thing to spend on the tab you last looked at four tabs ago.
    nonisolated static let keptPages = 4

    /// The pages this host is holding, most recently shown first — the order `dropping`
    /// measures the ceiling against.
    private var recent: [WKWebView] = []

    /// Show `next`, keep every other page whose tab still has it, and let the rest go.
    ///
    /// `live` is the window's pages (`store.everyTab.map(\.web)`); a held page that is not
    /// among them belongs to a tab that has been closed, and nothing will ever ask for it
    /// again. Letting go is not tidiness: a subview is a strong reference, so a page left
    /// here would keep its WebContent process — and its sound — for the life of the window.
    /// A suspended or torn-down tab needs no rule at all, because `Tab.release()` takes its
    /// old view out of whatever superview it is in before replacing it.
    ///
    /// ponytail: the pages are pruned on the way past rather than watched for. There is no
    /// notification for "this tab has gone", the card redraws on every selection anyway, and
    /// a window holds a handful of pages, so a pass over `subviews` per switch is cheaper
    /// than anything that would keep a register. Ceiling: a tab closed while the card is not
    /// redrawing keeps its page until the next switch, which is the next thing that happens.
    package func show(_ next: WKWebView, keeping live: [WKWebView] = []) {
        guard !CallPopout.holds(next) else { return }
        let outgoing = web
        if outgoing !== next { pageResizeOwnershipWillChange?() }
        if let outgoing, outgoing !== next { Inspector.hideAttached(to: outgoing, in: self) }
        if next.superview !== self {
            if let previousHost = next.superview {
                Inspector.hideAttached(to: next, in: previousHost)
                // Retire the previous host's resize owner before destination geometry.
                next.removeFromSuperview()
            }
            next.frame = bounds
            next.autoresizingMask = [.width, .height]
            addSubview(next)
            ground(next)
        }
        next.isHidden = false
        web = next
        if outgoing !== next { PageResizeStyle.warm(next) }
        recent.removeAll { $0 === next }
        recent.insert(next, at: 0)
        // WebKit's docked inspector is also a WKWebView sibling. Only pages we
        // mounted belong to the tab cache; pruning every web view removes the inspector.
        let held = recent.filter { $0.superview === self }
        let going = Set(WebHost.dropping(held.map(ObjectIdentifier.init),
                                         showing: ObjectIdentifier(next),
                                         live: live.map(ObjectIdentifier.init),
                                         recent: recent.map(ObjectIdentifier.init)))
        // The keyboard may not be left in a page nobody can see: AppKit does not resign a
        // first responder because its view was hidden, so typing would go on reaching the
        // tab you just left. Hand it to the page arriving — which is where taking the old
        // page out of the window used to leave it, only without the trip through nobody.
        // Only when the page being left is the one that actually holds it: a first
        // responder anywhere else in the window — the address pill, the find field — is
        // somebody's on purpose and a switch must not pull it into the page. Release it
        // before hiding: AppKit otherwise searches the whole SwiftUI key-view tree
        // synchronously while the Space's rows are being replaced. Focus the arriving
        // page next turn, after this rendering pass has finished.
        if let window, let outgoing, outgoing !== next,
           let holder = window.firstResponder as? NSView, holder.isDescendant(of: outgoing) {
            window.makeFirstResponder(nil)
            DispatchQueue.main.async { [weak self, weak next] in
                guard let self, let next, self.web === next, !next.isHidden,
                      next.window === window else { return }
                window.makeFirstResponder(next)
            }
        }
        for page in held where page !== next {
            if going.contains(ObjectIdentifier(page)) {
                Inspector.hideAttached(to: page, in: self)
                page.removeFromSuperview()
            }
            else { page.isHidden = true }
        }
        // A page let go of here, and a page some other host or a suspension took out from
        // under this one, must not be kept alive by the order alone.
        recent.removeAll { $0.superview !== self }
    }

    /// Put a floating call back without replacing the newer tab this host now shows.
    func restoreCallPage(_ page: WKWebView) {
        if web == nil || web === page { show(page); return }
        if page.superview !== self { page.removeFromSuperview() }
        page.frame = bounds
        page.autoresizingMask = [.width, .height]
        page.isHidden = true
        addSubview(page, positioned: .below, relativeTo: nil)
        ground(page)
        if !recent.contains(where: { $0 === page }) { recent.append(page) }
    }

    /// The held pages this host may let go of: everything that is neither the page being
    /// shown nor one of the `cap` most recently shown pages a tab still has. `recent` is the
    /// host's own order, newest first. Pure and over anything hashable.
    nonisolated static func dropping<T: Hashable>(_ held: [T], showing: T, live: [T],
                                                  recent: [T], cap: Int = keptPages) -> [T] {
        let alive = Set(live)
        var keep: Set<T> = [showing]
        for page in recent where alive.contains(page) && keep.count < cap { keep.insert(page) }
        return held.filter { !keep.contains($0) }
    }
}

/// A shared tab has one interactive page and a gray snapshot in its other windows.
struct TabPage: View {
    @EnvironmentObject var store: TabStore
    @ObservedObject var tab: Tab
    var offscreen = false
    var keepPages = false
    var pane = false

    var body: some View {
        if tab.tornDown || store.isTabLocked(tab.id) {
            Color.clear.accessibilityHidden(true)
        } else if tab.needsRecovery {
            if !offscreen { ToolsHooks.pageRecovery(tab) }
        } else if tab.suspended {
            Color.clear.accessibilityHidden(true)
        } else if store.ownsPage(tab) {
            if let session = tab.easelSession {
                EaselTabPage(session: session, store: store).id(tab.id)
            } else if let page = tab.vanePage {
                VanePageHost(session: page, store: store, tab: tab.id, pane: pane).id(tab.id)
            } else {
                DeveloperFrame(tab: tab) {
                    // SwiftUI may evaluate an already-mounted child's content closure
                    // once more while removing it after a close, unload or termination
                    // publication. Retired pages must never create a replacement view.
                    if !tab.tornDown && !tab.suspended && !tab.needsRecovery {
                        WebView(web: tab.web,
                            live: keepPages ? store.everyTab.filter {
                                $0.existingWeb != nil && store.ownsPage($0) && !store.isTabLocked($0.id)
                            }.compactMap(\.existingWeb) : [],
                            offscreen: offscreen, pane: pane, tab: tab, store: store)
                        .overlay {
                            if !offscreen { LinkPreviewOverlay(tab: tab) }
                        }
                    }
                }
                .overlay(alignment: .topLeading) { PasswordChooser(tab: tab) }
                // An extension driving this page through `chrome.debugger`, and the way to
                // stop it. On the page, so each pane of a split carries its own. At the
                // foot: the top belongs to the find bar and a local site's dev bar.
                .overlay(alignment: .bottom) {
                    if !offscreen {
                        ExtensionDebuggerBanner(debugger: store.extensions.debugger, host: store.extensions, tab: tab.id)
                    }
                }
            }
        } else if !offscreen {
            GeometryReader { geometry in
                ZStack {
                    Color(nsColor: .windowBackgroundColor)
                    if let image = tab.windowSnapshot {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                            .saturation(0)
                            .opacity(0.55)
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(tab.title), active in another window")
        }
    }
}

// MARK: - Window

/// The sidebar and page share a solid or glass background beneath the page card.
struct BrowserWindow: View {
    // BrowserWindowHost presents search above its native Space-swipe surfaces.
    // Standalone SwiftUI hosts retain the inline presentation.
    var presentsPalette = true
    @EnvironmentObject var store: TabStore

    var body: some View {
        // Read here, where the whole store is observed: the content below sits out tab
        // switches, and the environment only reaches it when the answer changes.
        BrowserWindowContent(store: store, presentsPalette: presentsPalette)
            .environment(\.splitShown, store.paneStripsShown)
    }
}

extension EnvironmentValues {
    /// Whether the selected tab is in a split. A split shows its panes' strips whether or
    /// not View › Show Toolbar is on, so the window's chrome lays out as if it were.
    @Entry var splitShown = false
}

/// The window's layout draws no tab: which one is selected is the page's business and the
/// rows', so the largest body in the app sits out every tab switch. See `ChromeObserved`.
private struct BrowserWindowContent: View {
    // Not `@ChromeObserved`: see `StoreSlice`.
    @SliceObserved<WindowContentSlice> var store: TabStore
    let presentsPalette: Bool
    @ObservedObject private var batterySaver = BatterySaver.shared
    // Handed to the Space catalog only; nothing here draws profile state.
    private let profiles = ProfileManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The sidebar sliding in over the page because the pointer went to the window's edge.
    private var peeking: Bool {
        get { store.sidebarPeeking }
        nonmutating set { store.sidebarPeeking = newValue }
    }
    @State private var peekTask: Task<Void, Never>?
    @Bindable private var library = Library.shared
    /// Available chrome width, capped once both navigation columns fit. The page
    /// still receives exact native geometry without republishing every window pixel.
    @State private var windowWidth: CGFloat = 0
    private var showsToolbar: Bool { MainToolbar.setting.shown }
    @Environment(\.splitShown) private var splitShown
    /// Not `@AppStorage`, for the reason `MainToolbar.setting` gives.
    @ScreenPref(BrowserPageFrame.hiddenKey) private var hidesWindowBorder = false
    @ScreenPref(BrowserPageFrame.thicknessKey) private var borderThickness = Double(Look.cardGap)
    private var pageGap: CGFloat { BrowserPageFrame.gap(hidden: hidesWindowBorder, thickness: borderThickness) }

    /// Whether the window is showing any chrome at all, which is what the traffic lights
    /// follow. The Library counts: it stands where the sidebar does, with the lights' own
    /// strip blank at the top of its rail, so a panel with no lights beside it is a hole.
    private var chrome: Bool { store.sidebarShown || peeking || store.libraryOpen }

    /// The Library consumes one retained worker snapshot for its cards and width.
    /// Card and width preparation reads in-memory DTOs during opening and layout.
    @StateObject private var librarySpaceLifetime = LibrarySpaceCatalogLifetime()
    private var librarySpaces: LibrarySpaceCatalog { librarySpaceLifetime.catalog }
    @State private var spaceCount = 0

    /// The rail plus its list column, or — in the Spaces section — a card per Space, up to
    /// what the page can spare. Keep its full width while sliding offscreen so the
    /// contents never reflow during a close. See `Library.panelWidth`.
    private var libraryWidth: CGFloat {
        return Library.panelWidth(section: library.section, spaces: spaceCount,
                                  private: store.isPrivate, available: windowWidth)
    }

    var body: some View {
        let chromeLayout = PageResizeLayout(librarySection: library.section, spaces: spaceCount,
                                            isPrivate: store.isPrivate)
        return ZStack(alignment: .leading) {
            SpaceGround()
            LibraryNavigationLayout(gesture: store.libraryGesture,
                libraryOpen: store.libraryOpen, sidebarShown: store.sidebarShown,
                floating: store.sidebarFloatingChrome,
                slideState: store.sidebarSlideState, pageGap: pageGap,
                panelWidth: libraryWidth, palettePresented: store.palette != nil,
                monitor: store.librarySwipeMonitor,
                page: WebCard(store: store, gap: pageGap)
                    .modifier(SidebarPageResizeMetadata(sidebarShown: store.sidebarShown,
                        layout: PageResizeLayout(librarySection: store.libraryOpen ? library.section : nil,
                            spaces: spaceCount, isPrivate: store.isPrivate,
                            enabled: store.libraryGesture.progress == nil && !store.spaceGesture.swiping,
                            libraryNavigationEnabled: !store.spaceGesture.swiping)))
                    .anchorPreference(key: ToastBounds.self, value: .bounds) { [.page: $0] },
                sidebar: sidebarSurface, panel: LibraryPanel())
            edgeStrip
            // On the seam, over the card: the sidebar's own trailing edge is what Arc's
            // resize handle is, and it has to be above the web view to see a drag at all.
            // Not while the Library is up: the rail is not the sidebar, and is not dragged.
            if store.sidebarShown && !store.libraryOpen {
                // Arc's rounded rule sits 4pt inside the sidebar's trailing edge.
                SidebarHandle(store: store)
                    .zIndex(1)
            }
            if presentsPalette { BrowserPaletteOverlay().zIndex(2) }
        }
        // The window is `.fullSizeContentView`, but SwiftUI still keeps a titlebar-sized
        // safe area at the top. Without this the sidebar's first row sits *below* the
        // traffic lights instead of beside them, and the card loses its top inset.
        .ignoresSafeArea()
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hidesWindowBorder)
        // Inside the sidebar animations below: a slide on the render server lands at once here.
        .sidebarServerSlide(store)
        .modifier(PeekContentTracking(area: store.peekContent))
        .modifier(SidebarToastPresentation(store: store))
        .modifier(DownloadFeedbackPresentation(store: store, chrome: chrome))
        // “Open “Zoom”?”, anchored to the window whose page asked. See ExternalApps.swift.
        .externalAppPrompt(store)
        .modifier(PageTranslationHost(store: store))
        .sheet(isPresented: $store.liveFolderSheet.presented(when: store.profileVisible)) {
            LiveFoldersHooks.sheet(store, nil)
        }
        .sheet(item: $store.tidyPreview.presented(when: store.profileVisible)) { preview in
            TidyHooks.previewSheet(store, preview)
        }
        .sheet(item: $store.workspaceSheet.presented(when: store.profileVisible)) { request in
            SpaceToolsHooks.templatesSheet(store, request)
        }
        .sheet(isPresented: $store.organizationSheet.presented(when: store.profileVisible)) {
            MenuHooks.organizationSheet(store)
        }
        .onGeometryChange(for: CGFloat.self) {
            chromeLayout.chromeWidth(at: $0.size.width)
        } action: { windowWidth = $0 }
        .environment(\.sidebarWindowWidth, windowWidth > 0 ? min(windowWidth, SidebarWidth.maximum + 200) : .infinity)
        .environment(\.librarySpaceCatalog, librarySpaces)
        .onAppear {
            if !store.isPrivate { librarySpaces.prepare(manager: profiles) }
        }
        .onReceive(librarySpaces.metadataChanges(manager: profiles)) { _ in
            let count = librarySpaces.spaces(manager: profiles).count
            if count != spaceCount { spaceCount = count }
            if !store.isPrivate { librarySpaces.prepare(manager: profiles) }
        }
        .onReceive(librarySpaces.$generation) { _ in
            let count = librarySpaces.spaces(manager: profiles).count
            if count != spaceCount { spaceCount = count }
        }
        .onChange(of: store.libraryOpen) {
            guard !store.isPrivate else { return }
            if store.libraryOpen { librarySpaces.prepare(manager: profiles, force: true) }
            else { librarySpaces.cancel() }
        }
        .onDisappear { librarySpaces.cancel() }
        // The page slides over as the panel takes its width, and back when it gives it up —
        // including when the Spaces section widens the panel to fit another card.
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: libraryWidth)
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.sidebarAnimation,
                   value: store.sidebarShown)
        .animation(reduceMotion || batterySaver.isActive ? nil
                   : Look.floatingSidebarAnimation, value: peeking)
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear, value: store.libraryOpen)
        .onChange(of: store.sidebarShown) { peekTask?.cancel() }
        // Opening the Library ends any peek in flight, for the same reason: the lights
        // belong to the rail's row now, not to a panel sliding in behind it.
        .onChange(of: store.libraryOpen) {
            if store.libraryOpen { peekTask?.cancel(); peeking = false }
        }
        .librarySwipe(store)
        .onAppear {
            store.applySpaceAppearance()
            // A peek carried over from another profile's window content has no poll yet.
            if peeking && !store.sidebarShown { endPeek() }
        }
        .environmentObject(store.spaceGesture)
        // A cached profile adopts the window's current presentation at rest. The
        // revision survives detachment, unlike the transaction used to write the model.
        .transaction(value: store.sidebarPresentationRevision) {
            $0.animation = nil
            $0.disablesAnimations = true
        }
        .spaceChrome(store)
        .vaneMotionPolicy()
        .background { WindowTitleSync() }
    }

    /// The 6pt of window edge that brings the sidebar back. Only live while it is away.
    @ViewBuilder private var edgeStrip: some View {
        // Not while the Library is open: the strip is under the panel, and a sidebar
        // peeking out from behind it is two sidebars.
        if !store.sidebarShown && !store.libraryOpen {
            Color.clear
                .frame(width: 6)
                .frame(maxHeight: .infinity)
                .contentShape(.rect)
                .onHover { if $0 { peekTask?.cancel(); peeking = true } }
                .accessibilityHidden(true)      // ⌘S is the accessible route back
        }
    }

    private var sidebarSurface: some View {
        // One sidebar for both presentations. ⌘S while peeking keeps this view alive:
        // only its inset and floating chrome settle away as the page makes room.
        // Retain its viewport while hidden too: realizing rows and native controls in
        // the reveal transaction stalls the slide partway through its first frames.
        let visible = store.sidebarShown || peeking
        let floating = store.sidebarFloatingChrome
        return Sidebar(store: store)
            // Press anchors stay mounted, inert, through a disable: covering the sidebar
            // otherwise removes one native view per control and re-adds it on the way back.
            .environment(\.sidebarRetainsControls, true)
            // Hidden, its window-drag ground still sits over the page's left edge (#988).
            .environment(\.windowDragGroundInSidebar, true)
            .modifier(SidebarSlideInertness(store: store, visible: visible,
                layout: SidebarSurfaceLayout(store: store, visible: visible, floating: floating,
                    libraryOpen: store.libraryOpen, peeking: !store.sidebarShown && peeking,
                    toolbar: (showsToolbar || splitShown) && !store.isLittle, pageGap: pageGap)))
            .background {
                SidebarSlideDriver(store: store, shown: store.sidebarShown, peeking: peeking)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
            // Above the page during edge reveal and dismissal; below the resize handle.
            .zIndex(1)
            .onHover { hovering in
                guard visible, !store.sidebarShown else { return }
                hovering ? peekTask?.cancel() : endPeek()
            }
    }

    /// Like Arc, leaving the panel doesn't close it: it stays out until the pointer is
    /// `Look.peekReleaseDistance` past its right edge, so overshooting it is harmless.
    /// A held bar (Site Controls open) keeps it out too: leaving the sidebar for its
    /// popover would otherwise slide the anchor away and disable the popover's controls.
    private func endPeek() {
        peekTask?.cancel()
        peekTask = Task {
            // ponytail: polls the pointer every 30ms, the page's WKWebView swallows hover;
            // an event monitor if this ever shows up in a profile.
            repeat { try? await Task.sleep(for: .milliseconds(30)) }
            while !Task.isCancelled && (store.barHeld > 0 || !pointerPastPeek)
            guard !Task.isCancelled else { return }
            peeking = false
        }
    }

    private var pointerPastPeek: Bool {
        guard let view = store.spaceGesture.sectionsView, let window = view.window else { return true }
        let edge = view.convert(view.bounds, to: nil).maxX
        let pointer = window.mouseLocationOutsideOfEventStream
        // Out of the window any other way ends it too, rather than polling on unseen.
        guard let content = window.contentView, content.frame.contains(pointer) else { return true }
        return pointer.x > edge + Look.peekReleaseDistance
    }
}

/// A render-server slide makes the sidebar inert until it lands (`SidebarSlideState`).
/// Read here, not in the window's body: its flips as a slide lands would otherwise re-run
/// the whole window.
private struct SidebarSlideInertness: ViewModifier {
    let store: TabStore
    let visible: Bool
    let layout: SidebarSurfaceLayout

    func body(content: Content) -> some View {
        let slide = store.sidebarSlideState
        let interactive = visible ? !slide.slidingIn : slide.holdingOut
        content
            .accessibilityHidden(!interactive || store.palette != nil || store.libraryOpen)
            .modifier(layout)
            .allowsHitTesting(interactive && !store.libraryOpen)
    }
}

/// Width changes relayout the surface without rebuilding its sidebar content.
private struct SidebarSurfaceLayout: ViewModifier {
    @WindowSidebarWidth private var width
    let store: TabStore
    let visible: Bool
    let floating: Bool
    let libraryOpen: Bool
    let peeking: Bool
    /// View › Show Toolbar keeps the lights on its row whether or not the sidebar is there.
    let toolbar: Bool
    let pageGap: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    func body(content: Content) -> some View {
        content
            .frame(width: width)
            .clipShape(.rect(cornerRadius: floating ? Look.floatingSidebarRadius : 0))
            .background {
                ZStack {
                    // Reduce Transparency is the blur view's own job, as it always was.
                    if floating && !store.isPrivate && BrowserThemes.shared.glass {
                        WindowGlass()
                    }
                    NativeThemeWashCopy(gesture: store.spaceGesture)
                }
                .clipShape(.rect(cornerRadius: Look.floatingSidebarRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: Look.floatingSidebarRadius)
                        .strokeBorder(Look.floatingSidebarStroke, lineWidth: Look.floatingSidebarStrokeWidth)
                }
                .shadow(color: Look.barShadow, radius: Look.barShadowRadius, y: Look.barShadowY)
                .opacity(floating ? 1 : 0)
                .allowsHitTesting(false)
            }
            .modifier(SidebarTrafficLightMotion(store: store,
                slide: visible ? 0 : -(width + 2 * Look.floatingSidebarGap),
                inset: floating ? Look.floatingSidebarGap : 0,
                // Lights that stay follow the peeking panel only while it is out: the panel
                // keeps its gap while it slides away, but the lights go back to the row.
                lightsInset: (toolbar ? peeking : floating) ? Look.floatingSidebarGap : 0,
                // Sliding out on the render server, it stays drawn while its layer leaves.
                visibility: visible || store.sidebarSlideState.holdingOut ? 1 : 0,
                libraryOpen: libraryOpen, peeking: peeking,
                stay: toolbar ? 1 : 0, pageGap: pageGap))
            // With the strip's own slide, so the lights arrive and leave with it.
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: toolbar)
    }
}

private struct SidebarToastPresentation: ViewModifier {
    @WindowSidebarWidth private var width
    let store: TabStore

    func body(content: Content) -> some View {
        content.modifier(ToastPresentation(store: store, sidebarWidth: width))
    }
}

/// The native page hosts need the raw shared preference for future window fitting.
/// Scope its changing environment to the page tree, including splits and offscreen pages.
private struct SidebarPageResizeMetadata: ViewModifier {
    @ObservedObject private var sidebar = SidebarWidth.shared
    let sidebarShown: Bool
    var layout: PageResizeLayout

    func body(content: Content) -> some View {
        var current = layout
        current.sidebarWidth = sidebarShown ? sidebar.width : 0
        return content.environment(\.pageResizeLayout, current)
    }
}

/// Shared by standalone SwiftUI windows and the native overlay above Space travel.
struct BrowserPaletteOverlay: View {
    @EnvironmentObject var store: TabStore

    var body: some View { BrowserPaletteOverlayContent(store: store) }
}

private struct BrowserPaletteOverlayContent: View {
    @ChromeObserved var store: TabStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @ObservedObject private var sidebar = SidebarWidth.shared
    private var sidebarWidth: CGFloat { SidebarWidth.inWindow(store) }

    var body: some View {
        ZStack {
            if let mode = store.palette {
                PaletteView(ownsAccessibilityModal: false, mode: mode) {
                    store.palette = nil
                    store.focusPage()
                }
                // It fades itself in (`PaletteAppear`); this is the close's fade.
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomLeading) {
            if store.palette != nil {
                // A profile can retain an open command bar while parked. App update
                // status belongs above its scrim, with the live action still reachable.
                // ToastPresentation covers the ordinary host while search is open.
                ToastHost(stickyOnly: true)
                    .frame(width: sidebarWidth)
                    .padding(.leading, store.sidebarShown || store.sidebarPeeking ? 0 : 16 - Look.inset)
                    .padding(.bottom, store.sidebarShown || store.sidebarPeeking
                             ? Look.footer + Look.footerInset + 2 * Look.inset : 16)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(store.palette == nil ? [] : .isModal)
        .accessibilityHidden(store.palette == nil)
        // Keep search's fade out of the sidebar's disabled-state transaction.
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.appear,
                   value: store.palette == nil)
    }
}

/// The window's ground: the space's colour, derived the way Arc derives a theme
/// from the hex, laid over the behind-window blur behind the sidebar *and* behind the gap
/// around the card, which is what makes the card read as floating on something rather than
/// sitting in a grey box. A space with no colour of its own wears its profile's — Arc has
/// no colourless space, and a grey slab was what the old fallback amounted to.
struct SpaceGround: View {
    @EnvironmentObject var store: TabStore

    var body: some View { SpaceGroundContent(store: store) }
}

private struct SpaceGroundContent: View {
    @WindowSidebarWidth private var sidebarWidth
    @SliceObserved<GroundSlice> var store: TabStore
    @EnvironmentObject private var gesture: SpaceGesture
    @ProfileChromeObserved var profiles = ProfileManager.shared
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Under Reduce Transparency the blur view turns opaque by itself, as it always has.
    private var glass: Bool { !store.isPrivate && BrowserThemes.shared.glass }

    var body: some View {
        let here = gesture.outgoing?.space ?? (store.isLittle ? store.chromeSpace : store.swipeSpace)
        let systemDark = here?.appearance == nil ? scheme == .dark
            : NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let mine = surface(of: here, systemDark: systemDark)
        let pull = pulled(from: mine, systemDark: systemDark)
        let wash = mine.mixed(towards: pull.surface, fraction: pull.fraction)
        ZStack {
            if glass { WindowGlass() }
            if store.isPrivate { Color(hex: Profile.incognito.colorHex) }
            NativeThemeWash(wash: wash, reduced: reduceMotion, gesture: gesture,
                            origin: mine, destination: pull.surface, fallback: store.profile,
                            profiles: profiles.profiles, systemDark: systemDark, glass: glass)
        }
        // Gesture transactions already own the travel and cancellation timing. Only a
        // direct Space change or a theme edit needs a local animation.
        .animation(reduceMotion || gesture.swiping ? nil : Look.spaceSlide, value: store.currentSpaceID)
        .animation(reduceMotion ? nil : Look.appear, value: store.spaceRevision)
        .animation(reduceMotion ? nil : Look.appear, value: store.littleDestinationSpace)
        .animation(Motion.reduced ? nil : Look.quick, value: glass)
        .animation(Motion.reduced ? nil : Look.quick, value: BrowserThemes.shared[scheme == .dark].sidebar)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func surface(of space: Space?, systemDark: Bool) -> ThemeWash {
        ThemeWash.space(space, fallback: store.profile, profiles: profiles.profiles, systemDark: systemDark, glass: glass)
    }

    /// The Space the fingers are pulling in, its grain, and how much of it is already
    /// showing. The gesture's captured strip is only touched
    /// while a swipe is actually live; at rest, and at the ends where the strip only
    /// rubber-bands, this is the current Space at fraction 0.
    ///
    /// The strip, so the wash pulls the *neighbour's* colour whichever profile owns it: at a
    /// profile boundary the ground has to arrive with the sections, or the window would cut
    /// to the new profile's colour after having slid to it.
    private func pulled(from here: ThemeWash, systemDark: Bool) -> (surface: ThemeWash, fraction: Double) {
        let width = sidebarWidth
        let drag = gesture.nativeDrag ?? gesture.drag
        // Zero progress still needs the destination: native tracking can advance the
        // wash without publishing another SwiftUI body update after a click starts.
        guard width > 0, let target = gesture.neighbour else { return (here, 0) }
        return (surface(of: target, systemDark: systemDark), Double(min(1, abs(drag / width))))
    }
}

// MARK: - The page

/// The web view and the controls that hover over it, with an optional frame.
struct WebCard: View {
    /// Not `@EnvironmentObject`: that redrew the card for every change to the store, a
    /// folder folding included. See `WebCardSlice`.
    @SliceObserved<WebCardSlice> var store: TabStore
    @Environment(\.libraryPageLeadingInset) private var libraryPageLeadingInset
    @ObservedObject private var batterySaver = BatterySaver.shared
    @ProfileChromeObserved private var profileManager = ProfileManager.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let gap: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.spaceChromeTheme) private var chromeTheme
    private var borderColor: Color {
        let colors = BrowserThemes.shared[scheme == .dark]
        return Color(hex: colors.border) ?? chromeTheme.sidebar?.color ?? .gray
    }
    @ScreenPref(BrowserPageFrame.opacityKey) private var storedBorderOpacity: Double? = nil
    private var borderOpacity: Double {
        BrowserPageFrame.opacity(stored: storedBorderOpacity, border: BrowserThemes.shared[scheme == .dark].border)
    }
    private var showsBorder: Bool { gap > 0 }
    private var loadingOnPage: Bool { gap < Look.loadingPill.height + 2 * Look.loadingInset }
    private var radius: CGFloat { showsBorder ? Look.pageRadius : 0 }
    private var showsToolbar: Bool { MainToolbar.setting.shown }
    /// View › Show Toolbar belongs to the browser window; Little Vane has its own bar.
    private var toolbar: Bool { showsToolbar && !store.isLittle }

    var body: some View {
        // View › Show Toolbar is part of the card, as in Arc: a strip inside its corners
        // with the page below it. The card's margins do not change.
        // A split gives each pane its own strip instead; see SplitView's `Pane`.
        VStack(spacing: 0) {
            if toolbar && (store.folderUnlockPage != nil || store.activeSplit == nil) {
                MainToolbarBar(tab: store.active)
                    .transition(.move(edge: .top))
            }
            // Peek centres on the page, under the strip, as in Arc.
            page.anchorPreference(key: PeekContentBounds.self, value: .bounds) { $0 }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: toolbar)
        .modifier(BrowserPageSurface(radius: radius, edgeToEdge: !showsBorder))
        // Mac style: a frameless page meets the docked sidebar at a hairline, as in Finder
        // and Safari, so a page the colour of the sidebar still has an edge.
        .overlay(alignment: .leading) {
            if !showsBorder, Look.mac, store.sidebarShown, !store.libraryOpen, !store.isLittle {
                MacSidebarSeparator()
            }
        }
        // Not in Little Vane: Arc's welcome back belongs to the browser window.
        .overlay { if !store.isLittle { UpdateSheen().clipShape(.rect(cornerRadius: radius)) } }
        // Arc's pill sits in the margin above the card, centred on it, clear of the page.
        .overlay(alignment: .top) {
            if !loadingOnPage, let tab = store.active {
                LoadingBar(tab: tab).id(tab.id)
                    .offset(y: -(gap + Look.loadingPill.height) / 2)
            }
        }
        .modifier(ExtensionSidePanelDock(host: store.extensions, store: store, current: store.current,
                                         radius: radius, edgeToEdge: !showsBorder))
        // Paint outwards into the existing inset, never over the document or its controls.
        .background {
            if showsBorder, borderOpacity > 0 {
                // Docked navigation already supplies the leading gutter. Keep thick
                // borders out from underneath its controls without moving the page.
                let docked = store.sidebarShown || store.libraryOpen
                let excess = docked ? max(0, gap - Look.inset) : 0
                RoundedRectangle(cornerRadius: radius + gap)
                    .strokeBorder(borderColor.opacity(borderOpacity), lineWidth: gap)
                    .mask { Rectangle().padding(.leading, excess) }
                    .padding(-gap)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // The visible card, not its outer gaps: the download box keeps equal insets from it.
        .modifier(DownloadFeedbackAnchor(target: .page))
        // No inset on the leading edge while the sidebar is docked — its own padding
        // already leaves the gap, and doubling it reads as a misaligned card. The Library's
        // column stands in the same place and leaves the same gap.
        .padding(.leading, libraryPageLeadingInset ?? (store.sidebarShown || store.libraryOpen ? 0 : gap))
        .padding([.top, .trailing, .bottom], gap)
    }

    private var page: some View {
        ZStack(alignment: .top) {
            // A split is one card holding several pages; everything that floats over the
            // page — find, the save prompt, the status bar — still belongs to `store.active`,
            // which *is* the active pane's tab.
            if let folder = store.folderUnlockPage {
                LockedFoldersHooks.lockedPage(folder)
                    .transition(.opacity)
            } else if let split = store.activeSplit {
                documentViewport { PageDropGap(split: split) { SplitPanes(split: split) } }
            } else if let tab = store.active {
                // The list of saved accounts hangs off a field *in this page*, so it is an
                // overlay on the page and not on the window's card — which is also what puts
                // it in the right pane in a split. See SplitView's own `Pane`.
                // No `.id(tab.id)`: one host for the life of the card, so switching tabs
                // unhides a page that is already drawn instead of tearing a host down and
                // building another — which is what made every switch blink the card's
                // background for a frame. `everyTab`, not `tabs`: the pages of a Space this
                // window is keeping alive behind the one on screen are exactly the ones the
                // swipe back has to find still hanging here. See `WebHost.show`.
                // Without the `.id` the card no longer rebuilds when `tab.web` is swapped
                // out from under it, which is safe only because the tab being shown is never
                // the one swapped: suspension excludes the active tab on both paths, the
                // idle timer and memory pressure. Entering a split takes this branch away
                // altogether and the held pages go with it.
                documentViewport { PageDropGap(split: nil) { TabPage(tab: tab, keepPages: true) } }
            } else {
                // No tabs: the sheet a page will land on, and nothing in it. With nothing
                // mounted there is also no WKWebView to argue with over a dropped file, so
                // the bare card is the one part of the page area that can take one: dropping
                // a PDF on a window showing nothing is not ambiguous. Everywhere else files
                // go to the sidebar — see `SidebarDrop`.
                EmptyPane(radius: radius, isPrivate: store.isPrivate)
                    .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                        Files.openDropped(providers, in: store)
                        return true
                    }
            }
            OffscreenPages()
            // A thin border cannot fit the loading pill either.
            if loadingOnPage, let tab = store.active {
                LoadingBar(tab: tab, onPage: true, hidden: store.findOpen).id(tab.id)
                    .padding(.top, Look.loadingInset)
            }
        }
        // Controls float over a viewport; their intrinsic widths must never
        // enlarge the page's layout proposal (especially next to Library).
        .overlay(alignment: .topTrailing) {
            VStack(spacing: 8) {
                if !profileManager.saveFailures.isEmpty {
                    ProfileSaveNotice(manager: profileManager)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.opacity)
                }
                if let notice = batterySaver.notice {
                    BatterySaverPopup(notice: notice, saver: batterySaver)
                        .id(notice.id)
                        .transition(.opacity)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if let id = store.splitFullNotice {
                    NoticePill(text: "Cannot Add New Pane")
                        .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
                        .id(id)
                        .transition(.opacity)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                if store.findOpen, let tab = store.active {
                    FindBar(tab: tab).frame(maxWidth: .infinity, alignment: .trailing)
                }
                // Under the address pill, at the top-right of the page card — where the
                // find bar goes, and where a browser's own chrome belongs.
                //
                // Mounted whether or not there is an offer, and the card decides for itself.
                // `TabStore` does not republish its tabs' changes, so a `tab.pendingSave !=
                // nil` test *here* is read once and never again — which is why the save
                // prompt has never actually appeared. The view has to be the one observing.
                if let tab = store.active {
                    PasswordOffer(tab: tab)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    TranslateOffer(tab: tab, store: store)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: batterySaver.notice?.id)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: store.splitFullNotice)
            .animation(reduceMotion || batterySaver.isActive ? nil : .easeOut(duration: 0.2),
                       value: profileManager.saveFailures)
        }
        // Drag targets stay above the page controls without determining its size.
        .overlay { SplitDropWell() }
        // The status bar: the hovered link's url, bottom-left, inside the card's clip the
        // way Arc's sits on the page rather than under it.
        .overlay(alignment: .bottomLeading) {
            ForEach(store.onScreenTabs) { tab in
                StatusBarView(tab: tab).padding(Look.statusInset)
            }
        }
        // ⌃⇥: the recent tabs, centred on the page rather than on the window.
        .overlay { TabSwitcherOverlay() }
    }

    /// The native viewport and the card share one width. Freezing only the
    /// document leaves uncovered space while closing and forces a second reflow
    /// when the gesture clears, after the surrounding card has already landed.
    private func documentViewport<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity,
                   alignment: .topLeading)
    }
}

/// The page area with no page in it: Arc draws the sheet the page will land on rather than
/// running the sidebar's colour across the whole window, so a browser with nothing open
/// still shows you where the next thing goes.
///
/// It is drawn *inside* `WebCard`'s own clip and padding, so it inherits the live card's
/// corner (`Look.pageRadius`) and gap exactly — nothing on screen moves when the first tab arrives, the outline
/// just fills with a page. One of these and never two: a window with no tab has no split to
/// divide, and the branch that draws it is the one where there is no tab at all. Little Vane
/// gets it too — ⌥⌘N opens one empty, and its card is this same `WebCard`.
struct EmptyPane: View {
    var radius: CGFloat = Look.pageRadius
    var isPrivate = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let themes = BrowserThemes.shared
        let separate = !isPrivate && themes[scheme == .dark].separateEmpty
        let glass = separate && !reduceTransparency && themes.glass
        let shape = RoundedRectangle(cornerRadius: radius)
        let fill = separate ? Color(hex: themes[scheme == .dark].empty) ?? Color(nsColor: Look.pageGround)
                            : (isPrivate ? Color.black : Look.emptyPaneFill)
        // Linked pages reveal the live Space wash. A separate tint needs its own
        // backdrop, otherwise the two tints stack and halve transparency at 50%.
        shape.fill(fill)
            .animation(Motion.reduced ? nil : Look.quick, value: fill)
            .opacity(glass ? themes.surface(dark: scheme == .dark).backgroundOpacity(glass: true, dark: scheme == .dark) : 1)
            .background {
                if glass { WindowGlass().clipShape(shape) }
            }
            .hairline(radius: radius)
            // Decoration. The window already says it has no tabs — the sidebar's empty list
            // and the command bar over it — and a second element saying so is noise.
            .accessibilityHidden(true)
    }
}

/// Arc's loading pill: a short capsule in the margin above the card, centred on it. Nothing
/// while the page is idle. A load breathes it in and out; one still going after about three
/// seconds stretches it into a track with a highlight sweeping across; when the load ends it
/// shrinks back and fades from wherever it was. Measured off Arc at 2x — see `Pose.at`.
///
/// It shows *that* the page is loading, not how far: Arc has no fill, and WebKit's
/// `estimatedProgress` jumps around too much to be worth reading as a proportion.
struct LoadingBar: View {
    @ObservedObject var tab: Tab
    /// Where there is no margin (popups, Little Vane) the pill sits on the page itself.
    var onPage = false
    /// On Little Vane's page the find bar shares that strip, so the pill steps aside.
    var hidden = false
    /// Popups have no tab row to announce loading; their capsule supplies that copy.
    var accessible = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var began: Date?
    @State private var ended: Date?

    /// What the pill is at a moment: its width, its own opacity, and in the wide phase the
    /// track's and the sweeping highlight's span (0…1 of the width).
    struct Pose: Equatable {
        var width: CGFloat, opacity: Double, track: Double = 0, sweep: ClosedRange<Double>? = nil

        static let pulse = 1.55      // one breath, out and back
        static let stretchAfter = 3.0 // a load this long goes wide, at the next trough
        static let stretch = 0.3      // pill → track
        static let lap = 1.2          // one pass of the highlight, gap included
        static let fade = 0.4         // the end, from any phase

        /// `t` is seconds since the load began; `since` is seconds since it ended, if it has.
        /// ponytail: a pure function of time instead of chained SwiftUI animations — a repeating
        /// animation cannot be stopped mid-breath and faded from where it is.
        static func at(_ t: Double, since end: Double? = nil, still: Bool = false) -> Pose {
            if still { return Pose(width: Look.loadingPill.width, opacity: end == nil ? 1 : 0) }
            // max: a paused timeline can hand back a date from before the load began.
            let live = max(0, end.map { t - $0 } ?? t)
            var s = shape(live)
            if let end {
                let k = min(1, end / fade)
                // Arc drops the sweep and pulls the track back in as one solid pill.
                if s.track > 0 { s = Pose(width: s.width, opacity: s.opacity) }
                s.width += (Look.loadingPill.width - s.width) * k
                s.opacity *= 1 - k
            }
            return s
        }

        private static func shape(_ t: Double) -> Pose {
            let wide = (stretchAfter / pulse).rounded(.up) * pulse
            guard t >= wide else {
                let b = pow(abs(sin(.pi * t / pulse)), 1.5)
                return Pose(width: Look.loadingPill.width * (0.85 + 0.15 * b), opacity: b)
            }
            let u = t - wide
            let grow = ease(min(1, u / stretch))
            let pill = Look.loadingPill.width
            let x = u.truncatingRemainder(dividingBy: lap)
            // The head crosses first, then the tail chases it out; a beat of empty track after.
            let head = ease(min(1, x / 0.4)), tail = ease(min(1, max(0, x - 0.4) / 0.4))
            return Pose(width: pill + (Look.loadingWide - pill) * grow, opacity: 1,
                         track: grow, sweep: head > tail ? tail...head : nil)
        }

        private static func ease(_ x: Double) -> Double { x * x * (3 - 2 * x) }
    }

    private var still: Bool { reduceMotion || batterySaver.isActive }

    var body: some View {
        // Core Animation plays the poses on the render server. A TimelineView here redrew the
        // window's whole SwiftUI graph on every frame of every page load.
        LoadingPillLayers(began: began, ended: ended, still: still, hidden: hidden, onPage: onPage)
        .onAppear { if tab.loading { began = .now } }
        .onChange(of: tab.loading) { _, loading in
            // A load that picks up again mid-fade carries on from where the pill was.
            if loading { if began == nil || ended == nil { began = .now }; ended = nil }
            else if began != nil { ended = .now }
        }
        // Once the fade is over, stop the clock.
        .task(id: ended) {
            guard ended != nil else { return }
            guard (try? await Task.sleep(for: .seconds(Pose.fade))) != nil, !tab.loading else { return }
            began = nil; ended = nil
        }
        .allowsHitTesting(false)
        // The main window already announces loading in its tab row; a popup has none.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading page")
        .accessibilityValue(Text("\(Int(tab.progress * 100))%"))
        .accessibilityHidden(!accessible || !tab.loading || hidden)
        .vaneMotionPolicy()
    }
}

/// The loading pill: `Pose.at` sampled once into keyframes, so a load costs the main
/// thread nothing per frame. Its frame is always the wide width so nothing beside it moves;
/// on a page of any colour the ink is a grey that shows on white and black.
private struct LoadingPillLayers: NSViewRepresentable {
    let began: Date?, ended: Date?, still: Bool, hidden: Bool, onPage: Bool
    @Environment(\.colorScheme) private var scheme

    func makeNSView(context: Context) -> View { View(frame: NSRect(x: 0, y: 0, width: Look.loadingWide, height: Look.loadingPill.height)) }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: View, context: Context) -> CGSize? {
        CGSize(width: Look.loadingWide, height: Look.loadingPill.height)
    }
    func updateNSView(_ view: View, context: Context) {
        view.apply(.init(began: began, ended: ended, still: still, hidden: hidden, onPage: onPage, dark: scheme == .dark))
    }

    final class View: NSView {
        package struct State: Equatable { var began: Date?, ended: Date?, still: Bool, hidden: Bool, onPage: Bool, dark: Bool }
        private let pill = CALayer(), track = CALayer(), fill = CALayer(), sweep = CALayer()
        private var state: State?
        typealias Pose = LoadingBar.Pose
        static let rate = 120.0
        /// Up to the first full lap of the wide phase, then one lap that repeats.
        static let wide = (Pose.stretchAfter / Pose.pulse).rounded(.up) * Pose.pulse
        static let intro = (0...Int((wide + Pose.lap) * rate)).map { Pose.at(Double($0) / rate) }
        static let lap = (0...Int(Pose.lap * rate)).map { Pose.at(wide + Pose.lap + Double($0) / rate) }

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            let h = Look.loadingPill.height
            pill.bounds = CGRect(x: 0, y: 0, width: Look.loadingPill.width, height: h)
            pill.cornerRadius = h / 2
            pill.masksToBounds = true
            for layer in [track, fill] {
                layer.anchorPoint = .zero
                layer.frame = CGRect(x: 0, y: 0, width: Look.loadingWide, height: h)
                pill.addSublayer(layer)
            }
            sweep.anchorPoint = CGPoint(x: 0, y: 0.5)
            sweep.bounds = CGRect(x: 0, y: 0, width: 0, height: h)
            sweep.position = CGPoint(x: 0, y: h / 2)
            pill.addSublayer(sweep)
            layer?.addSublayer(pill)
        }
        required init?(coder: NSCoder) { fatalError() }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            CATransaction.begin(); CATransaction.setDisableActions(true)
            pill.position = CGPoint(x: bounds.midX, y: bounds.midY)
            CATransaction.commit()
        }

        func apply(_ new: State) {
            guard new != state else { return }
            let old = state
            state = new
            CATransaction.begin(); CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            let ink = new.onPage ? NSColor(white: 0.5, alpha: 1) : NSColor(white: new.dark ? 1 : 0, alpha: 0.74)
            let trackInk = new.onPage ? NSColor(white: 0.5, alpha: 0.3) : NSColor(white: new.dark ? 1 : 0, alpha: 0.23)
            fill.backgroundColor = ink.cgColor; sweep.backgroundColor = ink.cgColor
            track.backgroundColor = trackInk.cgColor
            isHidden = new.hidden
            guard old?.began != new.began || old?.ended != new.ended || old?.still != new.still
                    || old?.hidden != new.hidden else { return }
            for layer in [pill, track, fill, sweep] { layer.removeAllAnimations() }
            guard let began = new.began, !new.hidden else { set(Pose(width: Look.loadingPill.width, opacity: 0)); return }
            if new.still { set(Pose.at(0, since: new.ended == nil ? nil : 1, still: true)); return }
            let now = Date(), media = pill.convertTime(CACurrentMediaTime(), from: nil)
            let t = now.timeIntervalSince(began)
            if let ended = new.ended {
                let since = now.timeIntervalSince(ended), at = ended.timeIntervalSince(began)
                set(Pose.at(at + Pose.fade, since: Pose.fade))
                guard since < Pose.fade else { return }
                let poses = (0...Int(Pose.fade * Self.rate)).map { Pose.at(at + Double($0) / Self.rate, since: Double($0) / Self.rate) }
                play(poses, begin: media - since, repeats: false)
                return
            }
            set(Self.lap[0])
            play(Self.intro, begin: media - t, repeats: false)
            let lapStart = Self.wide + Pose.lap
            play(Self.lap, begin: media - t + lapStart, repeats: true)
        }

        private func set(_ pose: Pose) {
            pill.bounds.size.width = pose.width
            pill.opacity = Float(pose.opacity)
            track.opacity = Float(pose.track)
            fill.opacity = pose.track > 0 ? 0 : 1
            sweep.position.x = pose.width * (pose.sweep?.lowerBound ?? 0)
            sweep.bounds.size.width = pose.sweep.map { pose.width * ($0.upperBound - $0.lowerBound) } ?? 0
        }

        private func play(_ poses: [Pose], begin: CFTimeInterval, repeats: Bool) {
            func add(_ layer: CALayer, _ path: String, _ values: [Double]) {
                let a = CAKeyframeAnimation(keyPath: path)
                a.values = values
                a.duration = Double(poses.count - 1) / Self.rate
                a.beginTime = begin
                a.repeatCount = repeats ? .infinity : 1
                a.isRemovedOnCompletion = !repeats
                layer.add(a, forKey: "\(path)\(repeats ? ".lap" : "")")
            }
            add(pill, "bounds.size.width", poses.map { $0.width })
            add(pill, "opacity", poses.map { $0.opacity })
            add(track, "opacity", poses.map { $0.track })
            add(fill, "opacity", poses.map { $0.track > 0 ? 0 : 1 })
            add(sweep, "position.x", poses.map { $0.width * ($0.sweep?.lowerBound ?? 0) })
            add(sweep, "bounds.size.width", poses.map { p in p.sweep.map { p.width * ($0.upperBound - $0.lowerBound) } ?? 0 })
        }
    }
}


// MARK: - Sidebar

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
    package static let popupKey = "sidebarPopupsBeside"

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
    @ScreenPref(SidebarToolPreferences.popupKey) private var beside = true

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
                SidebarPageTools(store: store, tab: tab, width: width - reserved).id(tab.id)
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
        .environment(\.extensionSidebarWidth, beside ? width : nil)
        .animation(quiet ? nil : Look.quick, value: mode)
        .animation(quiet ? nil : Look.quick, value: pins.map(\.uniqueIdentifier))
    }
}

struct QuickSiteTools: View {
    @ObservedObject var tab: Tab
    let visible: Bool
    var sidebarWidth: CGFloat? = nil

    // Reserve room for Page Menu (28), Extensions (28 + 6), and capsule padding (6).
    static func buttonWidth(sidebarWidth: CGFloat?, mac: Bool) -> CGFloat {
        let normal: CGFloat = mac ? Look.macHeaderControl : 30
        guard let sidebarWidth else { return normal }
        return min(normal, floor((sidebarWidth - 2 * Look.inset - 68) / 3))
    }

    // Distribute spare space across all four gaps, not just around the middle group.
    static func buttonSpacing(sidebarWidth: CGFloat?, mac: Bool) -> CGFloat {
        guard let sidebarWidth else { return 0 }
        let buttons = 3 * buttonWidth(sidebarWidth: sidebarWidth, mac: mac)
        return max(0, (sidebarWidth - 2 * Look.inset - 68 - buttons) / 4)
    }

    var body: some View {
        let width = Self.buttonWidth(sidebarWidth: sidebarWidth, mac: Look.mac)
        HStack(spacing: Self.buttonSpacing(sidebarWidth: sidebarWidth, mac: Look.mac)) {
            Button { Zoom.zoomOut(tab) } label: {
                Image(systemName: "minus").frame(width: width, height: MainToolbar.groupHeight)
            }.disabled(Zoom.stepDown(from: tab.zoom) == tab.zoom).help("Zoom Out").accessibilityLabel("Zoom Out")
            Button { Zoom.reset(tab) } label: {
                Text(tab.zoom, format: .percent.precision(.fractionLength(0)))
                    .font(Look.caption).monospacedDigit().minimumScaleFactor(0.65)
                    .frame(width: width, height: MainToolbar.groupHeight)
            }.disabled(tab.zoom == 1).help("Actual Size").accessibilityLabel("Actual Size")
            Button { Zoom.zoomIn(tab) } label: {
                Image(systemName: "plus").frame(width: width, height: MainToolbar.groupHeight)
            }.disabled(Zoom.stepUp(from: tab.zoom) == tab.zoom).help("Zoom In").accessibilityLabel("Zoom In")
        }
        .disabled(!visible || tab.currentURL.flatMap(SiteBoosts.origin) == nil)
        .padding(.horizontal, Look.mac ? 0 : 3)
        .chromeGlass(sidebarWidth == nil ? .capsule : .none)
    }
}

private struct SidebarPageTools: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let width: CGFloat

    var body: some View {
        // A non-web tab must not move every tab row under the pointer.
        HStack(spacing: 0) {
            if let url = tab.currentURL, SiteBoosts.origin(url) != nil {
                ToolbarPageMenu(store: store, tab: tab, url: url)
                    .tint(MacSurface.controlInk)
            } else {
                Image(systemName: "rectangle.bottomthird.inset.filled")
                    .frame(width: 28, height: 28).opacity(0.35).accessibilityHidden(true)
            }
            Spacer(minLength: 0)
            QuickSiteTools(tab: tab, visible: store.profileVisible && store.palette == nil,
                           sidebarWidth: width)
            Spacer(minLength: 0)
            ToolbarExtensions(store: store, tab: tab)
        }
        .font(Look.headerIcon)
        .foregroundStyle(MacSurface.controlInk)
        .buttonStyle(.plain)
        .frame(height: MainToolbar.groupHeight)
        .padding(.horizontal, Look.mac ? 4 : 0)
        .chromeGlass(.capsule)
    }
}

private struct Sidebar: View {
    // Not `@ChromeObserved`: see `StoreSlice`.
    @SliceObserved<SidebarChromeSlice> var store: TabStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isolatesSpaceContent = NativeSidebarBoundaryExperiment.enabled
    private var showsToolbar: Bool { MainToolbar.setting.shown }
    @Environment(\.splitShown) private var splitShown
    private var toolbar: Bool { (showsToolbar || splitShown) && !store.isLittle }
    /// Only View › Show Toolbar takes the pill. A split's strips take back and forward, but
    /// Arc keeps the sidebar's address pill for the pane you are in.
    private var pillAway: Bool { showsToolbar && !store.isLittle }
    @ScreenPref(SidebarToolPreferences.toolsKey) private var pageTools = false
    private var showsPageActions: Bool { pageTools && !toolbar && !store.isLittle && store.sidebarShown && !store.creatingSpace }
    @StateObject private var dropMarker = SidebarDropMarker()
    @StateObject private var downloadsHover = DownloadsHover()
    @State private var feedbackScope = FeedbackOcclusionScope()
    @StateObject private var dragPreview = SidebarDragPreview()
    private var pointer: SidebarPointer { store.sidebarPointer }
    @ScreenPref(LibraryHoverCategory.key) private var hoverCategory = "downloads"
    @State private var previewItems: [LibraryHoverItem] = []
    @ObservedObject private var batterySaver = BatterySaver.shared
    /// Only the hover preview is sized from the sidebar's height. Storing it as
    /// state rebuilt the whole sidebar on every frame of a vertical window
    /// resize; the box is always current, and the revision re-evaluates this
    /// view only while the preview is up.
    private final class Height { var value: CGFloat = 0 }
    @State private var sidebarHeight = Height()
    @State private var previewHeightRevision = 0

    private var downloads: DownloadLibrary { DownloadLibrary.library(for: store.profileID) }
    private var previewHeight: CGFloat {
        _ = previewHeightRevision
        return min(CGFloat(previewItems.count) * (Look.pillHeight + Look.rowGap) - Look.rowGap, // rows are pillHeight (DownloadsHover)
                   max(0, sidebarHeight.value - Look.footer - Look.footerInset - Look.topInset - 48))
    }
    /// Preferences and their renderer, and both ends of a row/tile morph, belong
    /// to the same hosting graph. Footer and address-pill anchors stay outside.
    private var spaceContent: some View {
        SidebarSpaceContent()
            .environment(\.feedbackOcclusionScope, feedbackScope)
            .overlay { SidebarDropLineOverlay(marker: dropMarker) }
            .overlay(alignment: .trailing) { PullPlus(store: store) }
    }

    var body: some View {
        SidebarChrome {
            // AppKit's, so a tab or Space change does not re-evaluate it (see `NativeTopRow`).
            // Mac style's glass groups are SwiftUI's, so its row stays there.
            Group {
                if Look.mac { TopRow(showsNavigation: !toolbar) } else { NativeTopRow(store: store, showsNavigation: !toolbar) }
            }
                .overlay(alignment: .bottom) {
                    // Where the pill stood, so empty Favourites still opens its drop tile
                    // under the top row while the toolbar has the pill.
                    if pillAway {
                        SidebarDragAnchor(preview: dragPreview, store: store, region: .pill)
                            .frame(height: 0)
                    }
                }
            // View › Show Toolbar takes the pill and buttons up to its own row, as Arc does.
            if !pillAway {
                // AppKit's, so a tab or Space change does not re-evaluate it (see `NativeAddressPill`).
                NativeAddressPill(store: store, pointer: pointer, dragPreview: dragPreview,
                                  showsPins: !showsPageActions)
                    // Arc's "drag a tab to the top of the sidebar" to make it a favourite: the
                    // pill is the top of the sidebar, and it is what the empty grid was dropped on.
                    .onDrop(of: [.plainText, .url],
                            delegate: TabDrop(store: store, target: nil, into: .favourite,
                                              axis: .horizontal, extent: 0, marker: dropMarker, side: .constant(nil),
                                              favouritePreview: dragPreview))
                    .modifier(MacCreateBeside(store: store, headerHasRoom: !toolbar))
                    .transition(.opacity)
            }
            if showsPageActions {
                SidebarPageActions(store: store)
                    .transition(.opacity)
            }
            ZStack {
            if store.creatingSpace {
                // Arc's Create a Space takes the whole strip, favourites included: the form
                // is about what comes next, not what is here.
                CreateSpaceForm(store: store)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
            Group {
                if isolatesSpaceContent {
                    NativeContentBoundary { spaceContent }
                } else {
                    spaceContent
                }
            }
            .transition(.move(edge: .leading).combined(with: .opacity))
            }
            }
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.spaceSlide, value: store.creatingSpace)
            // On the stack, not the list: the swipe has to keep working while the form is
            // standing where the list was, because swiping back is how the form is left.
            .spaceSwipe(store)
            // Keep the resting content inset, but let moving rows reach the sidebar edge.
            .padding(.horizontal, Look.inset)
            .mask {
                GeometryReader { geometry in
                    let height = max(1, geometry.size.height)
                    let covered = max(0, previewHeight)
                    ZStack {
                        Color.white.opacity(downloadsHover.isVisible ? 0 : 1)
                        LinearGradient(stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white, location: max(0, 1 - (covered + 40) / height)),
                            .init(color: .clear, location: max(0, 1 - covered / height)),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                }
            }
            .padding(.horizontal, -Look.inset)
            // AppKit's, so a tab or Space change does not re-evaluate it (see `NativeBottomRow`).
            NativeBottomRow(store: store, downloadsHover: downloadsHover, hasPreviewItems: !previewItems.isEmpty,
                            preparePreview: preparePreview, macDock: Look.mac && !pillAway)
                .frame(height: Look.footer)
                .overlay(alignment: .leading) {
                    // Where a download's flight lands: the Library glyph, measured in this
                    // graph because the glyph is drawn in a host of its own.
                    Color.clear
                        .frame(width: Look.footerControl, height: Look.footerControl)
                        .modifier(DownloadFeedbackAnchor(target: .bucket))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        }
        // The same motion as the toolbar arriving over the page.
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: toolbar)
        .environment(\.sidebarDropMarker, dropMarker)
        .environment(\.sidebarPointer, pointer)
        // Arc reveals the pill's glyphs and Today's Clear whenever the pointer is anywhere
        // over the sidebar. Only the readers re-render; this body does not read it.
        .background(SidebarPointerTracker(pointer: pointer))
        // Toasts and the mini audio player fade in above the footer and sit just
        // above it, over the list — the toast above the player, so neither covers the other.
        .overlay(alignment: .bottom) {
            VStack(spacing: Look.inset) {
                ToastAnchor(target: .sidebar, covered: downloadsHover.isVisible)
                MediaTrayView()
            }
                .padding(.bottom, Look.footer + Look.footerInset + Look.inset)
                .opacity(downloadsHover.isVisible ? 0 : 1)
                .allowsHitTesting(!downloadsHover.isVisible)
        }
        .overlay(alignment: .bottom) {
            if downloadsHover.isVisible && !previewItems.isEmpty {
                RecentLibraryPreview(items: previewItems, category: LibraryHoverCategory.resolve(hoverCategory),
                                     downloads: downloads, store: store, close: downloadsHover.dismiss)
                    .frame(height: max(0, previewHeight))
                    .background(FeedbackOccluder(scope: feedbackScope))
                    .contentShape(.rect)
                    .onHover { downloadsHover.setHovered($0, over: .preview) }
                    .padding(.bottom, Look.footer + Look.footerInset + Look.inset)
                    .transition(.opacity.combined(with: .offset(y: 4)))
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick,
                   value: downloadsHover.isVisible)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
            sidebarHeight.value = $0
            if downloadsHover.isVisible { previewHeightRevision &+= 1 }
        }
        .onAppear { _ = preparePreview() }
        .onChange(of: store.currentSpaceID) { downloadsHover.dismiss() }
        .onChange(of: store.profileID) { downloadsHover.dismiss(); _ = preparePreview() }
        .onChange(of: hoverCategory) { downloadsHover.dismiss(); _ = preparePreview() }
        // Received, not observed: a Space saved re-ran this whole sidebar for a preview
        // that is rarely up. On the next turn, once the Spaces are written.
        .onReceive(ProfileManager.shared.$spacesRevision.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if LibraryHoverCategory.resolve(hoverCategory) == .spaces { refreshPreview() }
        }
        .onReceive(easelChanges) { boards in
            previewItems = LibraryHoverItem.recent(.easels, boards: boards, isPrivate: store.isPrivate)
            if previewItems.isEmpty { downloadsHover.dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: Store.historyChanged)) { notification in
            guard LibraryHoverCategory.resolve(hoverCategory) == .history, !store.isPrivate,
                  notification.object as? Store === Store.store(for: store.profileID) else { return }
            refreshPreview()
        }
        .onChange(of: store.palette != nil) { downloadsHover.dismiss() }
        .onChange(of: store.sidebarShown || store.sidebarPeeking) { _, visible in
            if !visible { downloadsHover.dismiss() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            downloadsHover.dismiss()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            downloadsHover.dismiss()
        }
        .onDisappear { downloadsHover.dismiss() }
        .onChange(of: store.profileVisible) { _, visible in
            if !visible { downloadsHover.dismiss() }
        }
        .background(SidebarDragAnchor(preview: dragPreview, store: store, region: .root))
        .environmentObject(dragPreview)
        .environment(\.sidebarDragPreview, dragPreview)
        // Under everything in the sidebar, so a row, a button or the pill takes the pointer
        // first and only the bare ground picks the window up.
        .background(WindowDragArea())
        // Arc's other way of making a tab: drop a link, a url or a selection anywhere on the
        // sidebar. Outermost, so the per-section drop targets keep reordering to themselves.
        .onDrop(of: [.url, .fileURL, .plainText],
                delegate: SidebarDrop(store: store, favouritePreview: dragPreview))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Sidebar")
        .transaction { transaction in
            if batterySaver.isActive {
                transaction.animation = nil
                transaction.disablesAnimations = true
            }
        }
    }

    private func preparePreview() -> Bool {
        let category = LibraryHoverCategory.resolve(hoverCategory)
        guard category != .off, category.available(isPrivate: store.isPrivate) else {
            previewItems = []
            return false
        }
        if category == .downloads || category == .media { downloads.refreshMissing() }
        // Resolve only the selected source, once per hover, rather than querying history
        // or loading boards on every frame of a sidebar animation.
        previewItems = LibraryHoverItem.recent(category,
            downloads: downloads.items,
            boards: category == .easels
                ? EaselStore.shared(profileID: store.profileID, directory: Store.directory).boards : [],
            spaces: category == .spaces ? store.spaces : [],
            archived: category == .archived ? Archive.shared(for: store.profileID).entries : [],
            history: category == .history ? Store.store(for: store.profileID).history(limit: 4) : [],
            isPrivate: store.isPrivate)
        return !previewItems.isEmpty
    }

    private func refreshPreview() {
        if !preparePreview() { downloadsHover.dismiss() }
    }

    private var easelChanges: AnyPublisher<[EaselBoard], Never> {
        guard LibraryHoverCategory.resolve(hoverCategory) == .easels, !store.isPrivate else {
            return Empty().eraseToAnyPublisher()
        }
        return EaselStore.shared(profileID: store.profileID, directory: Store.directory)
            .$boards.dropFirst().eraseToAnyPublisher()
    }
}

/// The same, for the page's navigation buttons.
private struct ActiveNavButtons: View {
    @EnvironmentObject private var store: TabStore
    let spacing: CGFloat
    let showsSidebarToggle: Bool

    var body: some View {
        NavButtons(tab: store.active, spacing: spacing,
                   toggleSidebar: showsSidebarToggle ? { [store] in store.toggleSidebar() } : nil)
    }
}

/// Traffic lights, the sidebar toggle, and the page's own navigation. AppKit owns where the
/// lights are drawn, so the row is laid out around them.
package struct TopRow: View {
    @EnvironmentObject var store: TabStore
    var layoutWidth: CGFloat? = nil
    /// Off while View › Show Toolbar has the page's buttons; the lights and toggle stay.
    var showsNavigation = true

    package init(layoutWidth: CGFloat? = nil, showsNavigation: Bool = true) {
        self.layoutWidth = layoutWidth; self.showsNavigation = showsNavigation
    }

    package var body: some View {
        TopRowContent(store: store, layoutWidth: layoutWidth, showsNavigation: showsNavigation)
    }
}

private struct TopRowContent: View {
    @ChromeObserved var store: TabStore
    @WindowSidebarWidth private var sidebarWidth
    var layoutWidth: CGFloat? = nil
    var showsNavigation = true
    private var layout: SidebarChromeLayout {
        SidebarChromeLayout(width: layoutWidth ?? sidebarWidth, fullScreen: fullScreen)
    }
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Full screen hides the traffic lights, so the toggle takes their corner.
    @State private var fullScreen = false

    var body: some View {
        HStack(spacing: layout.headerSpacing) {
            if !fullScreen { Spacer().frame(width: Look.trafficLights) }
            if Look.mac, showsNavigation, layout.plusInHeader, !store.isPrivate {
                // Room for Create: the window's own controls (toggle, +) in one capsule by
                // the lights, the page's (back, forward, reload) in another at the end.
                HStack(spacing: Look.macCapsuleGap) {
                    toggle
                    MacCreateButton(store: store, placement: .toolbar)
                }
                .padding(.horizontal, Look.macCapsuleInset)
                .chromeGlass(.capsule)
                .padding(.leading, Look.inset / 2)
                Spacer(minLength: 0)
                ActiveNavButtons(spacing: Look.macCapsuleGap, showsSidebarToggle: false)
                    .padding(.horizontal, Look.macCapsuleInset)
                    .chromeGlass(.capsule)
                    .transition(.opacity)
            } else if Look.mac, showsNavigation {
                // Mac style groups the toggle with the page's buttons in one glass capsule
                // at the trailing edge, as Safari groups its sidebar's, which leaves the
                // lights clear room at a default width.
                Spacer(minLength: 0)
                HStack(spacing: 0) {
                    if !layout.usesOverflow { toggle }
                    ActiveNavButtons(spacing: 0, showsSidebarToggle: layout.usesOverflow)
                }
                .padding(.horizontal, Look.macCapsuleInset)
                .chromeGlass(.capsule)
                .transition(.opacity)
            } else {
                // Narrow, the toggle rides with the buttons; with them gone it stands alone.
                if !layout.usesOverflow || !showsNavigation { toggle.chromeGlass(.circle) }
                Spacer(minLength: 0)
                if showsNavigation {
                    ActiveNavButtons(spacing: layout.navigationSpacing, showsSidebarToggle: layout.usesOverflow)
                        .transition(.opacity)
                }
            }
        }
        .frame(height: Look.topRow)
        .buttonStyle(TactileButtonStyle())
        .font(Look.headerIcon)
        .foregroundStyle(Look.inkSecondary)
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: layout.usesOverflow)
        .onAppear { syncFullScreen() }
        // A parked profile has no window and misses its window's transitions, so re-read on
        // every return to view and on any window's transition, failed ones included.
        .onReceive(store.$profileVisible) { _ in syncFullScreen() }
        .onReceive(Self.fullScreenChanges) { syncFullScreen($0) }
    }

    private static let fullScreenChanges = NotificationCenter.default
        .publisher(for: NSWindow.willEnterFullScreenNotification)
        .merge(with: NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification),
               NotificationCenter.default.publisher(for: VaneWindow.fullScreenFailed))

    private func syncFullScreen(_ note: Notification? = nil) {
        // The welcome preview draws sample lights of its own beside the toggle.
        // A parked profile follows the window it is parked in, so a swipe pre-renders it right.
        guard layoutWidth == nil, let window = store.window ?? store.parkedIn else { return }
        let now: Bool
        // On `will…` the transition is what is about to show, whatever the mask says yet.
        switch (note?.object as? NSWindow === window) ? note?.name : nil {
        case NSWindow.willEnterFullScreenNotification?: now = true
        case NSWindow.willExitFullScreenNotification?: now = false
        default: now = window.styleMask.contains(.fullScreen)
        }
        if fullScreen != now { fullScreen = now }
    }

    private var toggle: some View {
        Button { store.toggleSidebar() } label: {
            Image(systemName: "sidebar.left").modifier(NavigationTarget())
        }
            .vaneTooltip("Toggle Sidebar", shortcut: Keybindings.binding(for: .toggleSidebar).display)
            .accessibilityLabel("Toggle Sidebar")
            .accessibilityValue(store.sidebarShown ? "Shown" : "Hidden")
    }
}

/// The page's back, forward and reload. With no page they stay where they are, disabled:
/// nothing in the sidebar's chrome may come and go because a tab closed — the user read
/// that as the window emptying out rather than as one tab going away.
struct NavButtons: View {
    let tab: Tab?
    var spacing: CGFloat = 6
    var toggleSidebar: (() -> Void)?
    /// False on an inactive split pane's strip, which keeps only back and forward.
    var reloads = true

    var body: some View {
        if let tab {
            LiveNavButtons(tab: tab, spacing: spacing, toggleSidebar: toggleSidebar, reloads: reloads)
        } else {
            NavGlyphs(tab: nil, back: false, forward: false, loading: false, spacing: spacing,
                      toggleSidebar: toggleSidebar, reloads: reloads)
        }
    }
}

/// Split from `NavGlyphs` only so the tab can be observed: `@ObservedObject` cannot be
/// optional, and the disabled state above has no tab to observe.
private struct LiveNavButtons: View {
    @ObservedObject var tab: Tab
    var spacing: CGFloat = 6
    var toggleSidebar: (() -> Void)?
    var reloads = true
    var body: some View {
        NavGlyphs(tab: tab, back: tab.canGoBack, forward: tab.canGoForward,
                  loading: tab.loading, spacing: spacing, toggleSidebar: toggleSidebar, reloads: reloads)
    }
}

private struct NavGlyphs: View {
    let tab: Tab?
    let back: Bool
    let forward: Bool
    let loading: Bool
    var spacing: CGFloat = 6
    var toggleSidebar: (() -> Void)?
    var reloads = true
    /// One per glyph, and kept across redraws: the AppKit view the menu hangs off is
    /// reached through it, and a new holder every frame would lose that view.
    @StateObject private var backMenu = HoldMenu()
    @StateObject private var forwardMenu = HoldMenu()
    @StateObject private var overflowMenu = ChromeMenuAnchor()
    @Environment(\.isEnabled) private var enabled
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Icon-only, so each one carries its own label and tooltip — without them
        // VoiceOver announces three identical "button"s.
        HStack(spacing: spacing) {
            Button { tab?.back() } label: {
                Image(systemName: "arrow.left")
                    .modifier(NavigationTarget())
            }
                .vaneTooltip("Back", hint: "Hold for recent pages", shortcut: "⌘[")
                .disabled(!back)
                .accessibilityLabel("Back")
                // Arc: hold it, or right-click it, for the pages behind this one.
                .holdMenu(backMenu, enabled: back, named: "Show History") {
                    tab.flatMap { NavHistory.menu(for: $0, back: true) }
                }
            Button { tab?.forward() } label: {
                Image(systemName: "arrow.right")
                    .modifier(NavigationTarget())
            }
                .vaneTooltip("Forward", hint: "Hold for recent pages", shortcut: "⌘]")
                .disabled(!forward)
                .accessibilityLabel("Forward")
                .holdMenu(forwardMenu, enabled: forward, named: "Show History") {
                    tab.flatMap { NavHistory.menu(for: $0, back: false) }
                }
            if let toggleSidebar {
                Button {
                    overflowMenu.show(NavigationOverflow.items(tab: tab, toggleSidebar: toggleSidebar),
                                      title: "Navigation Actions", showsPointer: true)
                } label: {
                    Image(systemName: "ellipsis").modifier(NavigationTarget())
                }
                .background { ChromeMenuAnchorView(anchor: overflowMenu) }
                .vaneTooltip("Navigation Actions", hint: "Reload and toggle sidebar")
                .accessibilityLabel("Navigation Actions")
                .onDisappear { dismissOverflow() }
            } else if reloads {
                Button {
                    if loading { tab?.stop() }
                    else { tab?.reload() }
                } label: {
                    // Both glyphs stay, crossfading by opacity. A symbol `contentTransition`
                    // makes the same fade but redraws the glyph through RenderBox every frame,
                    // which cost a tab open about a dozen frames while its page loaded.
                    ZStack {
                        Image(systemName: "arrow.clockwise").opacity(loading ? 0 : 1)
                        Image(systemName: "xmark").opacity(loading ? 1 : 0)
                    }
                        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: loading)
                        .modifier(NavigationTarget())
                }
                .vaneTooltip(loading ? "Stop Loading" : "Reload Page", shortcut: loading ? nil : "⌘R")
                .disabled(tab == nil)
                .accessibilityLabel(loading ? "Stop Loading" : "Reload Page")
                .transition(.opacity)
            }
        }
        .buttonStyle(TactileButtonStyle())
        .onChange(of: tab?.id) { dismissOverflow() }
        .onChange(of: loading) { dismissOverflow() }
        .onChange(of: enabled) { if !enabled { dismissOverflow() } }
    }

    private func dismissOverflow() {
        if overflowMenu.isPresented { ChromeMenu.shared.dismiss() }
    }
}

/// The target participates in layout, so Reload's hover edge ends on the address
/// pill's trailing edge. Equal slots also keep Stop from moving its neighbours.
private struct NavigationTarget: ViewModifier {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .frame(width: Look.headerControl, height: Look.headerControl)
            .background(enabled && hovering ? chromeTheme.hovered : .clear,
                        in: ChromeGlassHoverShape(round: Look.mac))
            .contentShape(.rect)
            .searchGatedHover($hovering)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: enabled && hovering)
            .vaneMotionPolicy()
    }
}

/// View › Show Toolbar (⇧⌘D, as in Arc): a strip at the top of the browser window's page
/// card with the page's back, forward and reload, its host, and its page actions. One
/// app-wide setting that outlives the window, like the sidebar's width. Little Vane and
/// Peek keep their own bar.
@MainActor package enum MainToolbar {
    static let prefKey = "mainWindowShowsToolbar"
    /// The strip's height, which is also how far the page's top edge moves.
    // Match the sidebar light centre and give the glass room for its edge and shadow.
    static var height: CGFloat { Look.mac ? 2 * Look.lightsCentre : Look.pillHeight }
    static var groupHeight: CGFloat { Look.mac ? Look.headerControl : 28 }
    /// With the sidebar away the lights step into the strip: in by the card's margin, and
    /// down onto the strip's centre line.
    static func lightsShift(pageGap: CGFloat) -> CGSize {
        CGSize(width: pageGap, height: pageGap + height / 2 - Look.lightsCentre)
    }
    package static var shown: Bool { setting.shown }
    /// The setting as the views read it. Not `@AppStorage`: that read delivers every defaults
    /// change made through `UserDefaults.vaneState` since the last one, and each such change
    /// re-ran the window's root view. A folder fold, which writes its shape there, paid about
    /// 5 ms of its first frame for it. Only `flip` writes the setting.
    static let setting = Setting()
    @MainActor @Observable final class Setting {
        fileprivate(set) var shown = UserDefaults.vane.bool(forKey: prefKey)
    }
    /// The front window's page is painted at its new height first, the way a sidebar
    /// close is, so the slide moves a finished page rather than reflowing it every frame.
    package static func toggle(in store: TabStore? = nil) {
        let store = store ?? TabStore.all.first { $0.window === NSApp.keyWindow && $0.profileVisible }
        if let store, let window = store.window as? VaneWindow,
           window.prepareToolbarToggle(store, commit: flip) { return }
        flip()
    }
    /// When the bar last came or went: its slide is still running for a moment after.
    private(set) static var flippedAt = Date.distantPast
    static var sliding: Bool { Date().timeIntervalSince(flippedAt) < UIAnimation.feedback.duration(0.15) + 0.05 }
    private static func flip() {
        flippedAt = Date()
        setting.shown.toggle()
        UserDefaults.vane.set(setting.shown, forKey: prefKey)
        rebuild()   // the menu item's tick
    }
}

// The palette and page are sibling, window-sized hosting views. Share only
// the active field's rect, not the toolbar or its navigation state.
@MainActor @Observable final class ToolbarAddressAnchor {
    var frame: CGRect = .zero
    // A split renders a toolbar even when View > Show Toolbar is off. Only
    // a click on that strip, not a click in the sidebar, should override it.
    var fromPane = false
}

enum ToolbarDensity: Equatable {
    case full, compact, menuOnly

    init(width: CGFloat, lights: Bool) {
        let room = width - (lights ? 120 : 0)
        self = room < 260 ? .menuOnly : room < 460 ? .compact : .full
    }
}

/// The Space heading owns the name and count whenever the tab list is visible.
/// A hover preview covers the toolbar without resizing the page: keep its slot
/// so navigation and the address field do not move under the pointer.
enum ToolbarSpacePlacement: Equatable {
    case absent, reserved, visible

    init(leads: Bool, docked: Bool, peeking: Bool, library: Bool) {
        if !leads || (docked && !library) { self = .absent }
        else if peeking && !library { self = .reserved }
        else { self = .visible }
    }
}

enum ToolbarSpaceSize: Equatable {
    case hidden, icon, counted

    init(width: CGFloat, lights: Bool) {
        let room = width - (lights ? 120 : 0)
        self = room >= 660 ? .counted : room >= 460 ? .icon : .hidden
    }
}

struct SpaceTabCount: Equatable {
    let value: Int
    var label: String { value == 1 ? "1 Tab" : "\(value) Tabs" }

    /// Favourites follow the profile, not the current Space.
    init(_ kinds: some Sequence<TabKind>) {
        value = kinds.reduce(0) { $0 + ($1 == .favourite ? 0 : 1) }
    }
}

private struct ToolbarSpaceMenu: View {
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
        let count = visible ? SpaceTabCount(store.tabs.lazy.map(\.kind)).label : ""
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
        .accessibilityLabel(name + ", " + count)
        .help(store.isPrivate ? name + " · " + count : name + " · " + count + " — Switch Space")
    }
}

/// The strip itself: the sidebar's own buttons, then the host centred as plain text, and
/// the pill's page actions at the trailing edge. With the sidebar away the strip in the
/// window's top-leading corner leads with the lights and the sidebar toggle, the sidebar's
/// top row without its buttons — unless the Library stands there with its own. Its empty
/// space drags the window, which matters then: it is the window's only title bar.
/// One per split pane, each about its own page, as in Arc.
struct MainToolbarBar: View {
    @EnvironmentObject private var store: TabStore
    @Environment(\.colorScheme) private var colorScheme
    let tab: Tab?
    /// Whether this strip is in the window's top-leading corner, where the lights go.
    var leads = true
    /// A split pane's strip: its bare ground carries the pane, as Arc's does — onto another
    /// gap in the split to reorder it, or onto the sidebar to take it out of the split.
    var pane = false
    /// A pane the keyboard is not in. Arc trims its strip to back, forward, the host and ×:
    /// reload and the page's actions belong to the pane you are working in.
    var inactive = false
    /// Under the pointer an inactive pane's strip shows its full controls, as Arc's does.
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var trimmed: Bool { inactive && !hovering }
    /// The page's own `theme-color`, which the strip wears as Arc's does; nil for a page
    /// that names none, which leaves the card's ground.
    @State private var theme: NSColor?
    @State private var toolsFit = false
    @State private var density = ToolbarDensity.full
    @State private var spaceSize = ToolbarSpaceSize.hidden

    var body: some View {
        let lights = leads && !store.sidebarShown && !store.libraryOpen
        let placement = ToolbarSpacePlacement(leads: leads, docked: store.sidebarShown,
                                              peeking: store.sidebarPeeking, library: store.libraryOpen)
        MainToolbarRow(spacing: Look.inset, fillsAddress: Look.mac) {
            HStack(spacing: Look.inset) {
                if lights {
                    TopRow(showsNavigation: false).fixedSize().transition(.opacity)
                }
                if placement != .absent, spaceSize != .hidden {
                    ToolbarSpaceMenu(store: store, size: spaceSize, visible: placement == .visible)
                        .transition(.opacity)
                }
                if density == .full {
                    NavButtons(tab: tab, spacing: Look.mac ? 0 : 6, reloads: !trimmed)
                        .chromeGlass(.capsule)
                }
            }
            // The host, then its page actions: two of the row's three parts.
            AddressPill(store: store, tab: tab, plain: true, actions: !trimmed,
                        close: pane ? { [weak store] in if let id = tab?.id { store?.archive(id) } } : nil)
        }
        .padding(.horizontal, Look.inset)
        .font(Look.headerIcon)
        .foregroundStyle(MacSurface.controlInk)
        .frame(height: MainToolbar.height)
        .environment(\.toolbarPinsFit, toolsFit)
        .environment(\.toolbarDensity, density)
        .onGeometryChange(for: ToolbarDensity.self) { [lights] proxy in
            ToolbarDensity(width: proxy.size.width, lights: lights)
        } action: { density = $0 }
        .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: density)
        .environment(\.popoverScheme, colorScheme)
        .onGeometryChange(for: Bool.self) { [lights] proxy in
            proxy.size.width >= (Look.mac && lights ? 840 : 720)
        } action: { toolsFit = $0 }
        .onGeometryChange(for: ToolbarSpaceSize.self) { [lights] in
            ToolbarSpaceSize(width: $0.size.width, lights: lights)
        } action: { spaceSize = $0 }
        .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: spaceSize)
        // Controls come and go with a fade, never a cut: on hover and as focus moves.
        .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: trimmed)
        .onHover { hovering = $0 }
        .background { if !pane { WindowDragArea() } }
        .modifier(PaneStripDrag(tab: pane ? tab : nil))
        // Glass follows the window, not the site's (occasionally neon) theme.
        .environment(\.colorScheme, Look.mac ? colorScheme : (theme.map { Self.light($0) ? .light : .dark } ?? colorScheme))
        // The page's colour, as Arc's strip wears it, else the card's own opaque ground.
        // Opaque on purpose: a window-glass strip per pane put live blur under the
        // floating sidebar and made its slide stutter.
        .background {
            if Look.mac {
                Color(nsColor: Look.pageGround)
                    .overlay { if let theme { Color(nsColor: theme).opacity(0.10) } }
            } else {
                Color(nsColor: theme ?? Look.pageGround)
            }
        }
        .onReceive(themes) { theme = $0 }
        .overlay(alignment: .bottom) { Rectangle().fill(Look.hairline).frame(height: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Toolbar")
    }
}

extension MainToolbarBar {
    /// The page's `theme-color` as it changes. KVO on the live web view only, so a tab that
    /// has none is not woken for its colour; the tab's own publications say when its web
    /// view has come or been replaced (a suspended tab returns on a fresh one).
    fileprivate var themes: AnyPublisher<NSColor?, Never> {
        guard let tab else { return Just(nil).eraseToAnyPublisher() }
        return tab.objectWillChange.receive(on: RunLoop.main).map { _ in () }.prepend(())
            .map { [weak tab] in tab?.existingWeb }
            .removeDuplicates { $0 === $1 }
            .map { web -> AnyPublisher<NSColor?, Never> in
                web.map { $0.publisher(for: \.themeColor).eraseToAnyPublisher() }
                    ?? Just(nil).eraseToAnyPublisher()
            }
            .switchToLatest()
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    fileprivate static func light(_ color: NSColor) -> Bool {
        guard let rgb = color.usingColorSpace(.sRGB) else { return true }
        return 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent > 0.55
    }
}

/// Arc's ⊟ on a pane's strip: where this pane sits, what joins it, and the split's shape.
private struct PaneSplitMenu: View {
    let store: TabStore
    let tab: Tab
    let split: Split

    var body: some View {
        let i = split.tabs.firstIndex(of: tab.id) ?? 0
        let (back, forward) = split.vertical ? ("Up", "Down") : ("Left", "Right")
        Menu {
            Button("Move \(back)", systemImage: split.vertical ? "arrow.up" : "arrow.left") {
                store.movePane(tab.id, to: Split.Slot(vertical: split.vertical, index: i - 1))
            }
            .disabled(i == 0)
            Button("Move \(forward)", systemImage: split.vertical ? "arrow.down" : "arrow.right") {
                store.movePane(tab.id, to: Split.Slot(vertical: split.vertical, index: i + 2))
            }
            .disabled(i == split.tabs.count - 1)
            Divider()
            Button("Add \(forward) Split", systemImage: "plus.rectangle") {
                store.focusPane(tab.id)
                store.addSplit(side: .trailing)
            }
            .disabled(split.isFull)
            Button("Add \(back) Split", systemImage: "plus.rectangle") {
                store.focusPane(tab.id)
                store.addSplit(side: .leading)
            }
            .disabled(split.isFull)
            Divider()
            Button("Separate Tab from Split", systemImage: "rectangle.portrait.and.arrow.right") {
                store.dropPane(tab.id)
            }
            Button(split.rotateTitle, systemImage: split.vertical ? "rectangle.split.2x1" : "rectangle.split.1x2") {
                store.rotateSplit(split)
            }
        } label: {
            Image(systemName: split.vertical ? "rectangle.split.1x2" : "rectangle.split.2x1")
                .frame(width: Look.control, height: Look.control)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(TactileButtonStyle())
        .fixedSize()
        .vaneTooltip("Split View")
        .accessibilityLabel("Split View")
    }
}

/// A pane's strip picks the pane up. The same payload as a sidebar row, so the sidebar and
/// the page's drop well take it as they take any tab; `fromPane` says to move the pane alone
/// rather than the split a sidebar row would carry.
private struct PaneStripDrag: ViewModifier {
    @EnvironmentObject private var store: TabStore
    /// A drag nobody received leaves the source unable to start another until it is drawn
    /// anew; reading this redraws the strip when its drag ends, as a sidebar row does.
    @ObservedObject private var release = DragRelease.shared
    @Environment(\.colorScheme) private var colorScheme
    let tab: Tab?
    /// The ghost is the pane as a sidebar row, not a picture of its strip: the strip's
    /// buttons and address said "toolbar" under the pointer, not "this tab".
    private static let ghostWidth: CGFloat = 240

    func body(content: Content) -> some View {
        if let tab {
            let _ = release.count(for: tab.id)
            content.onDrag {
                dragPayload(tab, in: store, ghost: AnyView(ghost(tab)), ghostWidth: Self.ghostWidth,
                            fromPane: true)
            } preview: {
                // The sidebar's own ghost follows the pointer when it has one; AppKit's
                // image as well would be a second tab under the pointer.
                if store.sidebarDragPreview == nil {
                    ghost(tab).frame(width: Self.ghostWidth)
                } else { Color.clear.frame(width: 1, height: 1) }
            }
        } else { content }
    }

    private func ghost(_ tab: Tab) -> some View {
        SidebarTabSurface(store: store, tab: tab, held: true, returnHovering: .constant(false),
                          pr: nil, action: {})
            .environment(\.colorScheme, colorScheme)
    }
}

/// Keep the address centred until that would squeeze it below a readable width.
/// Then move it just enough to use the gap between the actual controls.
struct MainToolbarRow: Layout {
    var spacing: CGFloat
    var fillsAddress = false

    func addressSlot(width: CGFloat, lead: CGFloat, trail: CGFloat) -> CGRect {
        let start = lead + spacing
        let end = width - trail - spacing
        if fillsAddress {
            return CGRect(x: start, y: 0, width: max(0, end - start), height: 0)
        }
        let centred = width - 2 * (max(lead, trail) + spacing)
        let room = min(max(0, end - start), max(140, centred))
        let x = max(start, min((width - room) / 2, end - room))
        return CGRect(x: x, y: 0, width: room, height: 0)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: proposal.width ?? 0,
               height: subviews.map { $0.sizeThatFits(.unspecified).height }.max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count >= 3, let first = subviews.first, let last = subviews.last else { return }
        let lead = first.sizeThatFits(.unspecified).width, trail = last.sizeThatFits(.unspecified).width
        first.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: .unspecified)
        last.place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: .unspecified)
        let slot = addressSlot(width: bounds.width, lead: lead, trail: trail)
        for middle in subviews.dropFirst().dropLast() {
            middle.place(at: CGPoint(x: bounds.minX + slot.midX, y: bounds.midY), anchor: .center,
                         proposal: ProposedViewSize(width: slot.width, height: bounds.height))
        }
    }
}

/// Where the address bar used to be. It is a button, not a field: typing happens in the
/// search bar, which is the one place in Vane a url or a search is entered.
/// With no address it shows a search prompt; clicking opens the search bar.
/// Loaded pages show the host, with copy and site controls available on hover.
package struct AddressPill: View {
    /// Handed in, not an `@EnvironmentObject`: observing the store re-ran this body, which
    /// reads the page's site permissions, for every publication — about 5 ms of a folder
    /// toggle. `PillBody` observes only what it draws; see `StoreSlice`.
    let store: TabStore
    let tab: Tab?
    var showsProfile = false
    var displayAddress: String? = nil
    var layoutWidth: CGFloat? = nil
    /// View › Show Toolbar's face: the host as centred text, no pill, actions trailing.
    var plain = false
    /// Plain only: whether the page's actions trail the host. An inactive pane has none.
    var actions = true
    /// Plain only: a split pane's ×, after everything else, as in Arc.
    var close: (() -> Void)? = nil
    @ObservedObject private var changes = SiteChanges.shared
    @State private var tabRevision: UInt = 0

    /// The memberwise initializer, spelled out so VaneWindows' welcome preview can draw one.
    package init(store: TabStore, tab: Tab?, showsProfile: Bool = false, displayAddress: String? = nil,
                 layoutWidth: CGFloat? = nil, plain: Bool = false, actions: Bool = true,
                 close: (() -> Void)? = nil) {
        self.store = store; self.tab = tab; self.showsProfile = showsProfile
        self.displayAddress = displayAddress; self.layoutWidth = layoutWidth; self.plain = plain
        self.actions = actions; self.close = close
    }

    package var body: some View {
        // Observe the optional page without branching around the pill itself. Its hover
        // and keyboard owner must survive a page → empty → page round trip.
        let _ = tabRevision
        let site = tab.map { SiteControlModel($0) } ?? SiteControlModel()
        PillBody(store: store, tab: tab, host: host, address: displayAddress ?? tab?.address ?? "", site: site,
                 zoom: PillState.zoomLabel(tab?.zoom ?? 1), showsProfile: showsProfile, layoutWidth: layoutWidth, plain: plain,
                 actions: actions, close: close)
            .onReceive(tab?.objectWillChange.eraseToAnyPublisher() ?? Empty().eraseToAnyPublisher()) {
                tabRevision &+= 1
            }
    }

    /// Read metadata here on every page notification, including permission changes.
    private var host: String {
        if let displayAddress { return displayAddress }
        guard let tab else { return "" }
        if tab.easelID != nil { return "Local Easel" }
        if let label = Files.pillLabel(tab.currentURL) { return label }
        return tab.address.isEmpty ? "Search or Enter URL" : tab.address
    }
}

private struct PillBody: View {
    @Environment(\.toolbarDensity) private var density
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.sidebarDropMarker) private var dropMarker
    /// Not `@EnvironmentObject`: that re-ran the pill, about 5 ms, for every publication
    /// of the store — a folder folding, a tab opening. See `StoreSlice`.
    @SliceObserved<PillSlice> var store: TabStore
    @Environment(\.sidebarDragPreview) private var dragPreview
    @WindowSidebarWidth private var sidebarWidth
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var compact: Bool { SidebarChromeLayout(width: layoutWidth ?? sidebarWidth).compact }
    let tab: Tab?
    let host: String
    let address: String
    /// Connection and permission status for the trailing site-controls button.
    var site = SiteControlModel()
    /// "125%" while the page is zoomed, nil at 100 %. Clicking it puts the page back.
    var zoom: String?
    var showsProfile = false
    var layoutWidth: CGFloat? = nil
    var plain = false
    var actions = true
    var close: (() -> Void)? = nil
    @State private var hovering = false
    @Environment(\.sidebarPointer) private var sidebarPointer
    @State private var showingSiteControls = false
    @State private var holdingBar = false
    @State private var pillFocused = false
    /// Width of the hover glyphs, and whether any is showing: hidden, they lend it to the host.
    @State private var glyphsWidth: CGFloat = 0
    @State private var glyphsShown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    private var field: some View {
        content
        .buttonStyle(TactileButtonStyle())
        .font(Look.pillGlyph)
        .foregroundStyle(showsProfile && !Look.mac ? Color.white.opacity(0.95) : (plain ? MacSurface.controlInk : Look.inkSecondary))
        .padding(.horizontal, plain ? Look.inset : Look.pillInset)
        .frame(height: plain ? Look.headerControl : Look.pillHeight)
        .frame(maxWidth: .infinity, alignment: plain ? .center : .leading)
        // A step up under the pointer, the way a row does: the pill is a button, and a
        // button that does not react reads as a label.
        .background {
            if showsProfile && !Look.mac {
                RoundedRectangle(cornerRadius: Look.pillRadius)
                    .fill(chromeTheme.bubble.opacity(0.8))
                    .overlay {
                        RoundedRectangle(cornerRadius: Look.pillRadius)
                            .fill(.white.opacity(hovering ? 0.08 : 0))
                    }
            } else if plain && Look.mac {
                // The toolbar wraps the page menu and field in one shared surface.
                Color.clear
            } else if plain {
                RoundedRectangle(cornerRadius: Look.cardRadius)
                    .fill(hovering ? Look.hairline : .clear)
            } else if Look.mac {
                // Mac style: Safari's address field, a quiet capsule.
                MacAddressFill(hovering: hovering)
            } else {
                RoundedRectangle(cornerRadius: Look.pillRadius)
                    .fill(hovering ? chromeTheme.selected : chromeTheme.pillFill)
            }
        }
    }

    /// Plain, the field and its actions are two separate parts of the toolbar's row.
    @ViewBuilder var body: some View {
        if plain && density == .menuOnly {
            // Reserve the middle slot without squeezing a noncompressible Page Menu
            // between the traffic lights and the trailing controls of a tiny split.
            Color.clear.frame(width: 0, height: 0)
            overflowMenu
                .frame(width: Look.headerControl, height: Look.headerControl)
                .chromeGlass(.circle)
                .onGeometryChange(for: CGRect?.self) { [active = tab === store.active] proxy in
                    active ? proxy.frame(in: .global) : nil
                } action: { frame in
                    if let frame { store.toolbarAddress.frame = frame }
                }
        } else if plain {
            HStack(spacing: 2) {
                if actions, let tab, let url = tab.currentURL, SiteBoosts.origin(url) != nil {
                    ToolbarPageMenu(store: store, tab: tab, url: url)
                        .padding(.leading, Look.mac ? 5 : 0)
                }
                pill
            }
            .background { if Look.mac { MacAddressFill(hovering: hovering) } }
            plainActions
        } else {
            pill
        }
    }

    private var pill: some View {
        return field
        .onGeometryChange(for: CGRect?.self) { [active = plain && tab === store.active] proxy in
            active ? proxy.frame(in: .global) : nil
        } action: { frame in
            if let frame { store.toolbarAddress.frame = frame }
        }
        .animation(reduced ? nil : Look.quick, value: hovering)
        .animation(reduced ? nil : Look.quick, value: compact)
        .vaneMotionPolicy()
        .contentShape(.rect)
        .background {
            if let dragPreview { SidebarDragAnchor(preview: dragPreview, store: store, region: .pill) }
        }
        .onHover { hovering = $0 }
        .onTapGesture { open() }
        .addressKeyboardAction(store: store, value: axValue, customActions: [
            ("Copy Link", copyLink),
            ("Site Controls", { if tab != nil, tab?.easelID == nil, !address.isEmpty { showingSiteControls = true } }),
            ("Actual Size", { if let tab, zoom != nil { Zoom.reset(tab) } })
        ], focusChanged: { pillFocused = $0 }, claims: !plain || tab == nil || (tab === store.active && MainToolbar.shown), action: open)
        // An auto-hidden Little Vane bar stays up while its field is in use.
        .preference(key: CompactBarEngaged.self, value: pillFocused || showingSiteControls)
        // Arc's "drag a tab to the top of the sidebar" to make it a favourite: the pill is
        // the top of the sidebar, and it is what the empty grid used to be dropped on.
        // Not the toolbar's host: that is the page's, not the top of the sidebar.
        .onDrop(of: plain ? [] : [.plainText, .url],
                delegate: TabDrop(store: store, target: nil, into: .favourite,
                                  axis: .horizontal, extent: 0, marker: dropMarker, side: .constant(nil),
                                  favouritePreview: dragPreview))

        .accessibilityElement(children: .contain)
        .onChange(of: tab?.id) { showingSiteControls = false }
        .onChange(of: address) { showingSiteControls = false }
        .onChange(of: store.palette != nil) { if store.palette != nil { showingSiteControls = false } }
        // A peeking sidebar stays out while its Site Controls popover is open.
        .onChange(of: showingSiteControls) { _, on in holdBar(on) }
        .onDisappear { holdBar(false) }
    }

    private func holdBar(_ on: Bool) {
        guard on != holdingBar else { return }
        holdingBar = on
        store.barHeld += on ? 1 : -1
    }

    /// The pill's own page actions, out in the open at the toolbar's trailing edge.
    private var plainActions: some View {
        // Always present, even empty: the toolbar's row places three parts.
        HStack(spacing: Look.pillGlyphGap) {
            if actions && density == .full {
                if let zoom, let tab { ZoomChip(label: zoom, tab: tab) }
                if !address.isEmpty, let tab, tab.easelID == nil {
                    ToolbarLinkPill(store: store, tab: tab, copied: store.feedback.copiedURL == address,
                                    copyLink: copyLink)
                        .transition(.opacity)
                }
            }
            HStack(spacing: Look.pillGlyphGap) {
                if actions {
                    HStack(spacing: Look.mac ? 0 : Look.pillGlyphGap) {
                        ToolbarExtensions(store: store, tab: tab)
                        overflowMenu.frame(width: Look.headerControl, height: Look.headerControl)
                    }
                    .transition(.opacity)
                }
                // A split pane's own menu, as Arc's ⊟ — on the pane you are in.
                if close != nil, actions, let tab, let split = store.split(containing: tab.id) {
                    PaneSplitMenu(store: store, tab: tab, split: split).transition(.opacity)
                }
                if let close {
                    Button(action: close) {
                        Image(systemName: "xmark").frame(width: Look.control, height: Look.control).contentShape(.rect)
                    }
                    .vaneTooltip("Close Tab", shortcut: "⌘W")
                    .accessibilityLabel("Close Tab")
                }
            }
            .chromeGlass(.capsule)
        }
        .buttonStyle(TactileButtonStyle())
        .font(Look.mac ? Look.headerIcon : Look.pillGlyph)
        .foregroundStyle(MacSurface.controlInk)
        .frame(height: Look.mac ? MainToolbar.groupHeight : nil)
    }

    @ViewBuilder private var content: some View {
        if showsProfile {
            profileContent
        } else if plain {
            HStack(spacing: Look.pillGlyphGap) {
                if address.isEmpty || site.insecure {
                    Image(systemName: address.isEmpty ? "magnifyingglass" : "exclamationmark.triangle")
                }
                Text(address.isEmpty ? "Search or Enter URL…" : host)
                    .font(Look.text).lineLimit(1).truncationMode(.head)
            }
            .accessibilityHidden(true)
            .vaneTooltip(address)
        } else if compact {
            HStack(spacing: Look.pillGlyphGap) {
                if address.isEmpty {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    Text("Search").font(Look.heading).lineLimit(1).accessibilityHidden(true)
                } else {
                    FadingHost(host: host)
                    .accessibilityHidden(true)
                    .vaneTooltip(address)
                }
                Spacer(minLength: 0)
                overflowMenu
            }
        } else {
            fullContent
        }
    }

    /// Little Vane keeps identity and page actions inside one wide address field.
    /// Navigation lives in the profile menu, leaving the centered host room to breathe.
    private var profileContent: some View {
        LittleArcAddressLayout() {
            Menu {
                Text(store.profile.name)
                Divider()
                Button("Back") { tab?.back() }.disabled(tab?.canGoBack != true)
                Button("Forward") { tab?.forward() }.disabled(tab?.canGoForward != true)
                Button(tab?.loading == true ? "Stop Loading" : "Reload Page") {
                    if tab?.loading == true { tab?.stop() } else { tab?.reload() }
                }.disabled(tab == nil)
                Button("Browser Settings") { SettingsWindow.show() }
            } label: {
                HStack(spacing: Look.captionGap) {
                    Image(systemName: store.isPrivate ? "eye.slash" : "person.crop.circle")
                    Text(store.profile.name).lineLimit(1).truncationMode(.tail)
                        .frame(maxWidth: 100)
                }
                .font(Look.footnote.weight(.semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .tint(Look.mac ? MacSurface.controlInk : .white)
            .padding(.horizontal, Look.captionGap)
            .padding(.vertical, Look.captionGap)
            .background((Look.mac ? Color.primary : .white).opacity(0.12), in: .capsule)
            .fixedSize()
            .accessibilityLabel("\(store.profile.name) profile and navigation")

            Text(address.isEmpty ? "Search or Enter URL…" : host)
                .accessibilityHidden(true)
                .font(Look.text).lineLimit(1).truncationMode(.head)
                .vaneTooltip(address)
            HStack(spacing: Look.pillGlyphGap) {
                if let zoom, let tab { ZoomChip(label: zoom, tab: tab) }
                overflowMenu
                if !address.isEmpty, let tab, tab.easelID == nil {
                    Button(action: copyLink) {
                        Image(systemName: "link").frame(width: Look.control, height: Look.control)
                    }
                    .vaneTooltip("Copy Link", shortcut: Keybindings.binding(for: .copyPageURL).display)
                    .accessibilityLabel("Copy Link")
                }
                PinnedExtensions(store: store, tab: tab)
            }
        }
    }

    private var overflowMenu: some View {
        PillOverflowMenu(store: store, tab: tab, address: address, zoom: zoom, showsProfile: showsProfile,
                         profileVisible: store.profileVisible, showingSiteControls: $showingSiteControls,
                         copyLink: copyLink, toolbar: plain, editAddress: open, closePane: close)
    }

    private var revealed: Bool { hovering || pillFocused || sidebarPointer?.inside == true }

    private var fullContent: some View {
        HStack(spacing: Look.pillGlyphGap) {
            PillAddressLabel(address: address, host: host, reduced: reduced)
            if let zoom, let tab { ZoomChip(label: zoom, tab: tab) }
        }
        // Arc's order: pinned extensions, Copy Link, Site Controls, all hidden until the
        // pointer is over the sidebar. Hidden, they lend their width to the host, as in Arc.
        .padding(.trailing, glyphsShown && glyphsWidth > 0 ? glyphsWidth + Look.pillGlyphGap - Look.pillGlyphOutset : 0)
        .overlay(alignment: .trailing) {
            HStack(spacing: Look.pillGlyphGap) {
                PinnedExtensions(store: store, tab: tab, revealed: revealed, reduced: reduced)
                if !address.isEmpty, let tab, tab.easelID == nil {
                    PillHoverGlyphs(tab: tab, site: site, showingSiteControls: $showingSiteControls,
                                    copied: store.feedback.copiedURL == address,
                                    profileVisible: store.profileVisible, address: address,
                                    revealed: revealed, copyLink: copyLink)
                        .transition(.opacity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { glyphsWidth = $0 }
            .padding(.trailing, -Look.pillGlyphOutset)
            .onPreferenceChange(PillGlyphsShown.self) { shown in
                // Paced with the glyphs' own fade rather than jumping under them as they go.
                withAnimation(reduced ? nil : Look.feedback) { glyphsShown = shown }
            }
        }
        .animation(reduced ? nil : Look.pillChange, value: address.isEmpty)
    }

    /// The address, and the two things the glyph and the chip say about it.
    private var axValue: String {
        var s = address.isEmpty ? "Empty" : address
        if site.insecure { s += ", not secure" }
        if let zoom { s += ", zoomed to \(zoom)" }
        return s
    }

    /// With a page, the bar opens on its address; with none, on nothing — and what is
    /// submitted becomes the window's first tab.
    private func open() {
        // A split pane's own toolbar points the bar at that pane first.
        if let tab, tab !== store.active { store.focusPane(tab.id) }
        store.toolbarAddress.fromPane = plain && close != nil
        store.palette = tab == nil && !(plain && MainToolbar.shown) ? .newTab : .address
    }

    private func copyLink() {
        guard let u = tab?.currentURL else { return }
        CleanLink.copy(u)
        store.feedback.copied(u)
        axAnnounce("Link copied.")
        Toasts.show("Copied URL", in: store)
    }
}

/// Keep page actions separate from extension pins, even when the pins change.
struct ToolbarLinkPill: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let copied: Bool
    let copyLink: () -> Void
    @StateObject private var shareAnchor = HoldMenu()
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let size = MainToolbar.groupHeight
        HStack(spacing: 0) {
            if !store.isPrivate {
                let saved = tab.kind == .favourite
                let title = saved ? "Unfavourite Tab" : "Favourite Tab"
                Button { store.toggleFavourite(tab.id) } label: {
                    Image(systemName: saved ? "star.fill" : "star")
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduced || Motion.reduced ? nil : Look.quick, value: saved)
                        .frame(width: size, height: size).contentShape(.rect)
                }
                .disabled(store.isTabLocked(tab.id))
                .vaneTooltip(title, shortcut: Keybindings.binding(for: .favouriteTab).display)
                .accessibilityLabel(title)
            }
            Button {
                guard let url = tab.currentURL else { return }
                shareAnchor.share(CleanLink.shareURL(for: url))
            } label: {
                CopyLinkGlyph(copied: copied, symbol: "square.and.arrow.up")
                    .frame(width: size, height: size).contentShape(.rect)
            }
            .overlay {
                SecondaryClickAnchor(holder: shareAnchor) { _ in copyLink() }
            }
            .disabled(tab.currentURL == nil)
            .vaneTooltip(copied ? "Link Copied" : "Share", hint: "Right-click to copy the link.")
            .accessibilityLabel("Share")
            .accessibilityAction(named: "Copy Link", copyLink)
        }
        .background(Look.mac ? Color.clear : Look.controlFill, in: .capsule)
        .chromeGlass(.capsule)
    }
}

/// Copy Link and Site Settings, the two glyphs Arc's pill grows on hover. Handed what it
/// draws of the store rather than observing it, so a tab opening does not re-run it.
struct PillHoverGlyphs: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tab: Tab
    let site: SiteControlModel
    @Binding var showingSiteControls: Bool
    /// The link was just copied (`InteractionFeedback.copiedURL`).
    let copied: Bool
    let profileVisible: Bool
    let address: String
    let revealed: Bool
    let copyLink: () -> Void
    @ObservedObject private var batterySaver = BatterySaver.shared
    @State private var copyFocused = false
    @State private var siteFocused = false
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private var visible: Bool { revealed || copyFocused || siteFocused || showingSiteControls }
    var body: some View {
        // Arc sets these two 28pt apart, centre to centre, tighter than the pill's other glyphs.
        HStack(spacing: Look.pillGlyphGap / 2) {
            Button { copyLink() } label: {
                CopyLinkGlyph(copied: copied)
                    .frame(width: Look.control, height: Look.control)
                    .contentShape(.rect)
                    .pillGlyphHitFrame(visible)
                    .modifier(PillGlyphReveal(visible: visible, reduced: reduced))
            }
                .vaneTooltip(copied ? "Link Copied" : "Copy Link",
                             shortcut: Keybindings.binding(for: .copyPageURL).display, enabled: visible)
                .accessibilityLabel("Copy Link")
                .accessibilityValue(copied ? "Copied" : "")
                .nativeSidebarKeyboardControl(focusChanged: { copyFocused = $0 })
            Button { showingSiteControls.toggle() } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 5.3, style: .continuous).strokeBorder(lineWidth: 1.25)
                    SiteControlsSliders().stroke(lineWidth: 1)
                }
                    .frame(width: 16, height: 16)
                    .overlay(alignment: .topTrailing) {
                        if site.badge != nil {
                            Circle().fill(Color.accentColor)
                                .frame(width: Look.badge, height: Look.badge)
                                .offset(x: Look.badgeOffset, y: -Look.badgeOffset)
                        }
                    }
                    .frame(width: Look.control, height: Look.control)
                    .background(showingSiteControls ? chromeTheme.hovered : .clear,
                                in: .rect(cornerRadius: Look.pillRadius))
                    .contentShape(.rect)
                    .pillGlyphHitFrame(visible)
                    .modifier(PillGlyphReveal(visible: visible, reduced: reduced))
            }
            .nativeSidebarKeyboardControl(focusChanged: { siteFocused = $0 })
            .foregroundStyle(site.insecure ? Look.warning : Look.inkSecondary)
            .background { SitePermissionAnchor(tabID: tab.id) }
            .vaneTooltip("Site Controls", hint: site.siteless ? nil : "\(site.title) — \(site.connection)", enabled: visible && !showingSiteControls)
            .accessibilityLabel("Site Controls")
            .accessibilityValue([site.connection, site.badge].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Shows what this site is allowed to do, and its zoom, extensions and data.")
            .popover(isPresented: $showingSiteControls.presented(when: profileVisible), arrowEdge: .bottom) {
                SpaceToolsHooks.siteControls(tab)
            }
        }
        .allowsHitTesting(visible)
        .accessibilityHidden(!visible)
        .preference(key: PillGlyphsShown.self, value: visible)
    }
}

/// The full pill's label: the search prompt sliding in from the left, or the host fading in.
struct PillAddressLabel: View {
    let address: String
    let host: String
    let reduced: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if address.isEmpty {
                HStack(spacing: Look.pillGlyphGap) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .accessibilityHidden(true)
                    Text("Search or Enter URL…").font(Look.heading).lineLimit(1)
                }
                .transition(.offset(x: -Look.pillPromptTravel).combined(with: .opacity))
            } else {
                FadingHost(host: host)
                    .vaneTooltip(address)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHidden(true)
        // Rebuild only the label when policy changes, settling a running transition
        // without replacing the pill's keyboard owner or its native buttons.
        .id(reduced)
    }
}

/// Page commands stay outside the address button's tap and accessibility targets.
/// The menu belongs to this pane, never to whichever window became key meanwhile.
struct ToolbarPageMenu: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let url: URL
    @ObservedObject private var reader = ReaderState.shared
    @ObservedObject private var translation = PageTranslation.shared
    @ObservedObject private var changes = SiteChanges.shared
    @State private var settings = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var muted: Bool { TabAudio.isMuted(tab) }

    func run(_ action: () -> Void) {
        guard store.profileVisible, tab.currentURL == url,
              store.tabs.contains(where: { $0 === tab }) else { return }
        if store.active !== tab {
            guard store.activeSplit?.contains(tab.id) == true else { return }
            store.focusPane(tab.id)
        }
        action()
    }

    var body: some View {
        Menu {
            audio
            Button { run { PictureInPicture.toggle(tab) } } label: {
                Label(tab.pictureInPicture ? "Exit Picture in Picture" : "Enter Picture in Picture",
                      systemImage: tab.pictureInPicture ? "pip.exit" : "pip.enter")
            }
            Divider()
            Button { run { store.togglePageFocus() } } label: {
                Label(store.pageFocused ? "Exit Focus Mode" : "Enable Focus Mode", systemImage: "scope")
            }
            reading
            translate
            Divider()
            Button { run { WebApps.installPage(tab) } } label: {
                Label("Install This Site as an App…", systemImage: "desktopcomputer.and.arrow.down")
            }.disabled(tab.isPrivate || tab.existingWeb == nil)
            Divider()
            zoom
            Button { run { settings = true } } label: {
                Label("Website Settings", systemImage: "gearshape")
            }
        } label: {
            Image(systemName: store.pageFocused ? "scope" : "rectangle.bottomthird.inset.filled")
                .frame(width: 28, height: 28)
                .overlay(alignment: .bottomTrailing) {
                    if muted || tab.audible {
                        Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(Color.accentColor)
                            .accessibilityHidden(true).transition(.opacity)
                    }
                }
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .animation(reduced || Motion.reduced ? nil : Look.quick, value: muted || tab.audible)
        .accessibilityLabel("Page Menu")
        .accessibilityValue(muted ? "Muted" : tab.audible ? "Playing audio" : "")
        .vaneTooltip("Page Menu", hint: "Audio, focus, reading, translation, zoom and website settings")
        .popover(isPresented: $settings.presented(when: store.profileVisible), arrowEdge: .bottom) {
            SpaceToolsHooks.siteControls(tab).toolbarPopoverSurface()
        }
        .onChange(of: tab.id) { settings = false }
        .onChange(of: url) { settings = false }
        .onChange(of: store.palette != nil) { if store.palette != nil { settings = false } }
    }

    private var audio: some View {
        Menu {
            Button(muted ? "Unmute This Tab" : "Mute This Tab") { run { TabAudio.toggleMute(tab) } }
            Button("Mute Other Playing Tabs") {
                run {
                    for other in store.tabs where other !== tab && other.audible && other.existingWeb != nil {
                        TabAudio.setMuted(other, true)
                    }
                }
            }
        } label: {
            Label(muted ? "Unmute Audio" : "Mute Audio", systemImage: muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
    }

    private var reading: some View {
        Menu {
            Button(Reader.isOn(tab) ? "Exit Reader" : "Enter Reader") { run { Reader.toggle(tab) } }
                .disabled(!tab.readerAvailable && !Reader.isOn(tab))
            ReaderPreferencesMenu(tab: tab)
        } label: { Label("Reader Mode", systemImage: "doc.plaintext") }
    }

    private var translate: some View {
        Menu {
            Button(PageTranslation.title(for: tab)) { run { PageTranslation.toggle(tab, in: store) } }
            if !tab.isPrivate, let host = PageTranslation.site(of: tab) {
                Toggle("Offer to Translate", isOn: Binding(get: {
                    !PageTranslation.neverListed(host, in: PageTranslation.neverTranslated(profileID: tab.profileID))
                }, set: { on in
                    run { PageTranslation.setOffers(on, host: host, tab: tab); SiteChanges.shared.bump() }
                }))
            }
        } label: { Label("Translate", systemImage: "translate") }
    }

    private var zoom: some View {
        Menu {
            Button("Zoom In") { run { Zoom.zoomIn(tab) } }.disabled(Zoom.stepUp(from: tab.zoom) == tab.zoom)
            Button("Zoom Out") { run { Zoom.zoomOut(tab) } }.disabled(Zoom.stepDown(from: tab.zoom) == tab.zoom)
            Button("Actual Size") { run { Zoom.reset(tab) } }.disabled(tab.zoom == 1)
        } label: { Label("Zoom — \(Int((tab.zoom * 100).rounded()))%", systemImage: "plus.magnifyingglass") }
    }
}

/// The pill's ellipsis: its page actions, and Site Controls' popover where the narrow pill
/// has no glyph for it.
struct PillOverflowMenu: View {
    let store: TabStore
    let tab: Tab?
    let address: String
    let zoom: String?
    var showsProfile = false
    let profileVisible: Bool
    @Binding var showingSiteControls: Bool
    let copyLink: () -> Void
    var toolbar = false
    var editAddress: (() -> Void)? = nil
    var closePane: (() -> Void)? = nil
    @Environment(\.toolbarDensity) private var density
    @StateObject private var overflowAnchor = ActionAnchor()

    var body: some View {
        Menu {
            if toolbar {
                if density == .menuOnly {
                    if let editAddress { Button("Edit Address", systemImage: "pencil", action: editAddress) }
                    if let tab, let split = store.split(containing: tab.id) {
                        PaneSplitMenu(store: store, tab: tab, split: split)
                    }
                    if let closePane { Button("Close Tab", systemImage: "xmark", action: closePane) }
                    Divider()
                }
                if density != .full && store.pageFocused {
                    Button("Exit Focus Mode", systemImage: "scope") { store.togglePageFocus() }
                }
                if density != .full, let tab {
                    Button("Back", systemImage: "arrow.left") { tab.back() }.disabled(!tab.canGoBack)
                    Button("Forward", systemImage: "arrow.right") { tab.forward() }.disabled(!tab.canGoForward)
                    Button(tab.loading ? "Stop Loading" : "Reload Page", systemImage: tab.loading ? "xmark" : "arrow.clockwise") {
                        if tab.loading { tab.stop() } else { tab.reload() }
                    }
                    Divider()
                }
                if density != .full, let tab, tab.easelID == nil, let url = tab.currentURL {
                    ShareLink(item: CleanLink.shareURL(for: url)) { Label("Share…", systemImage: "square.and.arrow.up") }
                }
                Button("Copy Link", systemImage: "link", action: copyLink).disabled(tab == nil)
                if density != .full, !store.isPrivate, let tab, tab.easelID == nil, !address.isEmpty {
                    Button(tab.kind == .favourite ? "Unfavourite Tab" : "Favourite Tab", systemImage: tab.kind == .favourite ? "star.fill" : "star") {
                        store.toggleFavourite(tab.id)
                    }
                    .disabled(store.isTabLocked(tab.id))
                }
                if let tab, tab.easelID == nil, !address.isEmpty {
                    Divider()
                    Button("Site Controls", systemImage: "slider.horizontal.3") { showingSiteControls = true }
                    if tab.readerAvailable || Reader.isOn(tab) {
                        Button(Reader.isOn(tab) ? "Exit Reader" : "Enter Reader", systemImage: "doc.plaintext") { Reader.toggle(tab) }
                        ReaderPreferencesMenu(tab: tab)
                    }
                    Button(PageTranslation.title(for: tab), systemImage: "translate") { PageTranslation.toggle(tab, in: store) }
                    Divider()
                    Button(store.isPrivate ? "Save for Offline (Unavailable in Private Browsing)" : "Save for Offline", systemImage: "arrow.down.circle") {
                        Task { await ReaderHooks.saveForOffline(tab, store) }
                    }.disabled(!Reader.canSaveForOffline(tab: tab, in: store))
                    if !store.isPrivate { Button("Reading Queue", systemImage: "books.vertical") { Library.open(.readingQueue, in: store) } }
                }
                if let zoom, let tab {
                    Button("Actual Size (\(zoom))", systemImage: "textformat.size") { Zoom.reset(tab) }
                }
                PinnedExtensionMenu(store: store, tab: tab, anchor: overflowAnchor)
                Divider()
                Button("Browser Settings", systemImage: "gearshape") { SettingsWindow.show() }
            } else {
                Button("Copy Link", action: copyLink).disabled(tab == nil)
                Button("Browser Settings") { SettingsWindow.show() }
                if let tab, tab.easelID == nil, !address.isEmpty {
                    Button("Site Controls") { showingSiteControls = true }
                    if tab.readerAvailable || Reader.isOn(tab) {
                        Button(Reader.isOn(tab) ? "Exit Reader" : "Enter Reader") { Reader.toggle(tab) }
                        ReaderPreferencesMenu(tab: tab)
                    }
                    Button(PageTranslation.title(for: tab)) { PageTranslation.toggle(tab, in: store) }
                    Button(store.isPrivate ? "Save for Offline (Unavailable in Private Browsing)" : "Save for Offline") {
                        Task { await ReaderHooks.saveForOffline(tab, store) }
                    }.disabled(!Reader.canSaveForOffline(tab: tab, in: store))
                    if !store.isPrivate { Button("Reading Queue") { Library.open(.readingQueue, in: store) } }
                }
                if let zoom, let tab {
                    Button("Actual Size (\(zoom))") { Zoom.reset(tab) }
                }
                PinnedExtensionMenu(store: store, tab: tab, anchor: overflowAnchor)
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: toolbar && Look.mac ? Look.headerControl : nil,
                       height: toolbar && Look.mac ? Look.headerControl : nil)
                .contentShape(.rect)
        }
        .menuStyle(.borderlessButton).tint(showsProfile && !Look.mac ? .white : (toolbar ? MacSurface.controlInk : Look.inkSecondary))
        .menuIndicator(.hidden)
        .fixedSize()
        .actionAnchor(overflowAnchor)
        .background { if let tab { SitePermissionAnchor(tabID: tab.id) } }
        .vaneTooltip("Page Actions", hint: "Copy, reader, site controls, and extensions")
        .accessibilityLabel("Page Actions")
        .popover(isPresented: $showingSiteControls.presented(when: profileVisible), arrowEdge: .bottom) {
            if let tab {
                if toolbar { SpaceToolsHooks.siteControls(tab).toolbarPopoverSurface() }
                else { SpaceToolsHooks.siteControls(tab) }
            }
        }
    }
}

/// Arc's overlong host: no ellipsis; the end of the host stays put and its start fades out.
struct FadingHost: View {
    let host: String
    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(host).lineLimit(1)
            Text(host).lineLimit(1).fixedSize()
                // Ideal 0: otherwise `ViewThatFits` finds no fit and lets the text spill out.
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .trailing)
                .clipped()
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0),
                                             .init(color: .black, location: 1)],
                                     startPoint: .leading, endPoint: .init(x: 0.12, y: 0.5)))
        }
        .font(Look.text)
    }
}

/// Arc's Site Controls glyph, traced from its pill: a squircle a size above the link
/// (32px to 25px) holding two hollow-knobbed sliders drawn a hair thinner than the box.
/// SF's slider.horizontal.2.square has tighter corners and solid knobs.
private struct SiteControlsSliders: Shape {
    func path(in r: CGRect) -> Path {
        let s = r.width, k = s * 0.078
        var p = Path()
        for (y, knob) in [(0.375, 0.58), (0.625, 0.42)] {
            let cy = r.minY + s * y, cx = r.minX + s * knob
            p.move(to: CGPoint(x: r.minX + s * 0.26, y: cy)); p.addLine(to: CGPoint(x: cx - k, y: cy))
            p.move(to: CGPoint(x: cx + k, y: cy)); p.addLine(to: CGPoint(x: r.minX + s * 0.75, y: cy))
            p.addEllipse(in: CGRect(x: cx - k, y: cy - k, width: 2 * k, height: 2 * k))
        }
        return p
    }
}

/// Whether any of the pill's hover glyphs is showing, so the host knows to make room.
struct PillGlyphsShown: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

/// Where each of the pill's glyphs takes clicks, in the pill's space: the sidebar's AppKit pill
/// hands clicks between them (in the gaps) to the pill itself, as SwiftUI's hit testing did.
struct PillGlyphHitFrames: PreferenceKey {
    static let space = "nativeAddressPill"
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    func pillGlyphHitFrame(_ live: Bool) -> some View {
        background { GeometryReader { Color.clear.preference(key: PillGlyphHitFrames.self, value: live ? [$0.frame(in: .named(PillGlyphHitFrames.space))] : []) } }
    }
}

/// Only paint is replaced on a motion-policy change; the Button retains focus.
private struct PillGlyphReveal: ViewModifier {
    let visible: Bool
    let reduced: Bool
    func body(content: Content) -> some View {
        content.opacity(visible ? 1 : 0)
            .animation(reduced ? nil : Look.feedback, value: visible)
            .id(reduced)
    }
}

/// Arc's pinned extensions: an extension's action button, in the pill. Up to
/// `ExtensionPins.cap` of them, in the order they were pinned, and in a private window only
/// the extensions that have been let into private browsing.
///
/// ponytail: no reserved slot. An unpinned browser's pill is exactly the pill it was, and
/// the width goes when the pin is made rather than being held empty against the chance of
/// one. In the sidebar pill they fade in with Copy Link and Site Controls, as in Arc.
struct PinnedExtensions: View {
    /// The window, not the tab, decides which extensions are pinned here: the pill keeps its
    /// glyphs with no tab open, the way the back and forward buttons keep theirs.
    let store: TabStore
    let tab: Tab?
    var revealed = true
    var reduced = false
    /// A badge is not on the tab: the extension sets it, and `ExtensionHost`'s
    /// `didUpdate` delegate bumps this. No timer.
    @ObservedObject private var changes = SiteChanges.shared

    var body: some View {
        let host = ExtensionHost.host(for: store.profileID)
        ForEach(host.pinned(private: store.isPrivate), id: \.uniqueIdentifier) { context in
            ExtensionGlyph(host: host, tab: tab, context: context, revealed: revealed, reduced: reduced)
        }
    }
}

/// Narrow address pills keep extension actions in a menu anchored to the pill.
private struct PinnedExtensionMenu: View {
    let store: TabStore
    let tab: Tab?
    let anchor: ActionAnchor
    @ObservedObject private var changes = SiteChanges.shared

    var body: some View {
        let host = ExtensionHost.host(for: store.profileID)
        let pinned = host.pinned(private: store.isPrivate)
        if !pinned.isEmpty {
            Divider()
            ForEach(pinned, id: \.uniqueIdentifier) { context in
                Button {
                    if let tab { host.run(context, for: tab, from: anchor.view) }
                } label: {
                    Label {
                        Text(context.webExtension.displayName ?? "Extension")
                    } icon: {
                        ActionIcon(host: host, context: context, tab: tab, badge: nil)
                    }
                }
                .disabled(tab == nil || host.action(context, for: tab)?.isEnabled == false)
            }
        }
    }
}

private extension EnvironmentValues {
    @Entry var toolbarPinsFit = false
    @Entry var toolbarDensity = ToolbarDensity.full
}

extension EnvironmentValues {
    @Entry var popoverScheme: ColorScheme? = nil
}

// The page tint controls toolbar ink, not the native popover floating above it.
private struct ToolbarPopoverSurface: ViewModifier {
    @Environment(\.popoverScheme) private var browser
    @Environment(\.colorScheme) private var inherited
    @ScreenPref(SidebarToolPreferences.glassKey) private var glass = false

    func body(content: Content) -> some View {
        let scheme = browser ?? inherited
        content
            .foregroundStyle(Color.primary)
            .background {
                // AppKit already blurs the page behind the popover and its arrow.
                // A toolbar tinted for the opposite scheme needs a stronger contrast guard.
                let wash = scheme == inherited ? (scheme == .dark ? 0 : 0.18) : 0.92
                Color(white: scheme == .dark ? 0.14 : 0.98)
                    .opacity(Look.mac || glass ? wash : 1)
            }
            .environment(\.colorScheme, scheme)
    }
}

extension View {
    func toolbarPopoverSurface() -> some View { modifier(ToolbarPopoverSurface()) }
}

/// Popovers follow the browser, never the active page's tint or sidebar theme.
package enum ToolbarMenuInk {
    package static var detail: Color { Color.primary.opacity(0.78) }
}

/// Full-width action targets, with the same feedback in site and extension menus.
package struct ToolbarMenuActionStyle: ButtonStyle {
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled
    package init() {}

    package func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .contentShape(.rect)
            .background(Color.primary.opacity(!enabled ? 0 : configuration.isPressed ? 0.16 : hovering ? 0.09 : 0),
                        in: .rect(cornerRadius: 7))
            .opacity(enabled ? 1 : 0.5)
            .onHover { hovering = $0 }
            .animation(Motion.reduced ? nil : Look.quick, value: hovering)
            .vaneMotionPolicy()
    }
}

/// The toolbar always has a front door to extensions, even with no pins.
private struct ToolbarExtensions: View {
    @ObservedObject var store: TabStore
    let tab: Tab?
    @Environment(\.toolbarPinsFit) private var wide
    @ObservedObject private var changes = SiteChanges.shared
    @StateObject private var anchor = ActionAnchor()
    @State private var showing = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        let host = ExtensionHost.host(for: store.profileID)
        let contexts = host.visible(private: store.isPrivate)
        let pins = wide ? host.pinned(private: store.isPrivate) : []
        HStack(spacing: 0) {
            ForEach(pins, id: \.uniqueIdentifier) { context in
                ExtensionGlyph(host: host, tab: tab, context: context, reduced: reduced || Motion.reduced,
                               target: MainToolbar.groupHeight).transition(.opacity)
            }
            Button { showing.toggle() } label: {
                Image(systemName: "puzzlepiece.extension")
                    .frame(width: 28, height: 28)
                    .background(Look.ink(showing ? 0.16 : 0), in: Circle())
                    .contentShape(Rectangle())
            }
            .actionAnchor(anchor)
            .accessibilityLabel("Extensions")
            .vaneTooltip("Extensions")
            .popover(isPresented: $showing.presented(when: store.profileVisible), arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Extensions", systemImage: "puzzlepiece.extension")
                        .font(.headline).padding(.horizontal, 8).padding(.top, 4)
                        .accessibilityAddTraits(.isHeader)
                    Divider()
                    if contexts.isEmpty {
                        Text(store.isPrivate ? "No extensions enabled in private windows." : "No enabled extensions.")
                            .foregroundStyle(ToolbarMenuInk.detail).padding(.horizontal, 8).padding(.vertical, 4)
                    } else {
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(contexts, id: \.uniqueIdentifier) { context in
                                    row(host, context)
                                }
                            }
                        }.frame(height: min(320, CGFloat(contexts.count) * 34))
                    }
                    Divider()
                    Button("Manage Extensions…", systemImage: "gearshape") {
                        showing = false
                        ExtensionMenu.afterMenu {
                            guard store.profileVisible, store.extensions === host else { return }
                            ExtensionHooks.openManagement(host, nil, store)
                        }
                    }
                }
                .buttonStyle(ToolbarMenuActionStyle())
                .font(.body)
                .padding(10).frame(width: 352, alignment: .leading)
                .toolbarPopoverSurface()
            }
        }
        .padding(.horizontal, Look.mac ? 2 : 3)
        .animation(reduced || Motion.reduced ? nil : Look.quick, value: pins.map(\.uniqueIdentifier))
        .onChange(of: tab?.id) { showing = false }
        .onChange(of: store.profileVisible) { showing = false }
        .onChange(of: store.palette != nil) { if store.palette != nil { showing = false } }
    }

    private func row(_ host: ExtensionHost, _ context: WKWebExtensionContext) -> some View {
        let action = host.action(context, for: tab)
        let name = context.webExtension.displayName ?? "Extension"
        let pinned = host.isPinned(context)
        let title = pinned ? "Unpin " + name : "Pin " + name
        return HStack {
            Button {
                guard store.profileVisible, let tab, tab.profileID == store.profileID, tab.isPrivate == store.isPrivate,
                      host.visible(in: tab).contains(where: { $0 === context }) else { return }
                showing = false
                host.run(context, for: tab, from: anchor.view)
            } label: {
                HStack {
                    ActionIcon(host: host, context: context, tab: tab, badge: action.flatMap { ExtensionPins.badge($0.badgeText) })
                    Text(name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .help(name)
            .disabled(tab == nil || action?.isEnabled == false)
            .contextMenu { ExtensionMenu(host: host, context: context, tab: tab) { showing = false } }
            Button {
                guard store.profileVisible, store.extensions === host,
                      host.visible(private: store.isPrivate).contains(where: { $0 === context }) else { return }
                host.togglePin(context)
            } label: {
                Image(systemName: pinned ? "pin.fill" : "pin")
                    .foregroundStyle(pinned ? Color.primary : ToolbarMenuInk.detail)
                    .frame(width: 28, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(CompactControlStyle(size: 28))
            .disabled(!pinned && !host.canPin)
            .accessibilityLabel(title)
            .help(!pinned && !host.canPin ? "Unpin another extension first" : title)
        }.frame(height: 32)
    }
}

/// One pinned extension's action, as a glyph in the pill: its icon, its badge, and a click
/// that runs it — opening its popup against this pill, so a Little Vane and a private
/// window each get their own.
private struct ExtensionGlyph: View {
    let host: ExtensionHost
    let tab: Tab?
    let context: WKWebExtensionContext
    var revealed = true
    var reduced = false
    var target: CGFloat? = nil
    @StateObject private var anchor = ActionAnchor()
    @FocusState private var focused: Bool
    /// Like Site Controls: keyboard focus or its own open popup keeps it up. The popup is
    /// read on render, so it holds the glyph while the pointer moves into it.
    /// ponytail: popup close isn't published; the glyph settles on the next hover change.
    private var visible: Bool { revealed || focused || host.actionPopupWindow(context, for: tab) != nil }

    var body: some View {
        // Every string built before the chain: a modifier chain this long with the work
        // inline is what the type checker gives up on.
        let now = state
        let live: Bool = now.note == nil
        let help: String = now.note.map { "\(name) — \($0)" } ?? name
        let value: String = [now.badge, now.note].compactMap { $0 }.joined(separator: ", ")
        let hint: String = live ? "Runs this extension on this page." : ""
        glyph(badge: now.badge, live: live)
            .actionAnchor(anchor)
            .contextMenu { ExtensionMenu(host: host, context: context, tab: tab) }
            .vaneTooltip(help)
            // One element: the badge drawn on the icon is a `Text`, and without this it is
            // published as a second button of its own beside the glyph.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityValue(value)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(hint)
            .accessibilityAction { press() }
            .accessibilityActions { ExtensionMenu(host: host, context: context, tab: tab).accessibility }
            .opacity(visible ? 1 : 0)
            .animation(reduced ? nil : Look.feedback, value: visible)
            .allowsHitTesting(visible)
            .pillGlyphHitFrame(visible)
            .accessibilityHidden(!visible)
            .preference(key: PillGlyphsShown.self, value: visible)
    }

    /// A `Button`, which consumes its own click the way the pill's Copy Link glyph does —
    /// but never `.disabled`, because a disabled button stops hit-testing altogether and the
    /// click falls through to the pill, which opens the search bar. A glyph that looks
    /// unpressable must not quietly do something else instead, so it stays live, swallows
    /// the click and does nothing with it.
    private func glyph(badge: String?, live: Bool) -> some View {
        Button(action: press) {
            ActionIcon(host: host, context: context, tab: tab, badge: badge)
                .frame(width: target, height: target).contentShape(.rect)
        }
        .buttonStyle(TactileButtonStyle())
        .focused($focused)
        .opacity(live ? 1 : Look.dimmed)
    }

    /// What the action says about itself right now. `note` is why it is not pressable, and
    /// nil when it is: a pinned glyph is drawn whatever the window holds, but it only runs on a page, and only while its extension
    /// leaves the action enabled.
    private var state: (badge: String?, note: String?) {
        let action = host.action(context, for: tab)
        let badge = action.flatMap { ExtensionPins.badge($0.badgeText) }
        if tab == nil { return (badge, "No page open") }
        if action?.isEnabled == false { return (badge, "Not available on this page") }
        return (badge, nil)
    }

    private func press() {
        guard let tab, state.note == nil else { return }
        if host.actionPopupWindow(context, for: tab) != nil {
            host.closeActionPopup(context, for: tab)
            return
        }
        host.run(context, for: tab, from: anchor.view)
    }

    private var name: String { context.webExtension.displayName ?? "Extension" }
}

/// "125%" in the pill while the page is zoomed. A click is Actual Size.
struct ZoomChip: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let label: String
    let tab: Tab
    var body: some View {
        Button { Zoom.reset(tab) } label: {
            Text(label)
                .font(Look.caption)
                .padding(.horizontal, 5)
                .frame(height: Look.chip - 6)
                .background(chromeTheme.selected, in: .rect(cornerRadius: Look.chipRadius))
        }
        .vaneTooltip("Zoom · \(label)", hint: "Reset to actual size", shortcut: Keybindings.binding(for: .actualSize).display)
        .accessibilityLabel("Zoom \(label)")
        .accessibilityHint("Resets the page to actual size.")
    }
}

// MARK: - Favourites

/// Arc's Favourites: a grid of tiles at the very top, above the space's name. A place, not
/// a page. A tile stays put when its page is closed (`TabStore.close` parks it), it never
/// auto-archives, and only Unfavourite — or a drag down into one of the lists — takes it
/// out. Columns follow the count (`TabStore.favouriteColumns`), so one favourite is one wide
/// tile and seven are a 4-wide grid, never two fixed slots.
/// Empty, it is nothing at all — Arc's fresh space is the pill and then the space's name,
/// no placeholder. Approaching the empty area reveals the first favourite's landing tile.
private struct Favorites: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.sidebarDropMarker) private var dropMarker
    @SidebarMembershipObserved var store: TabStore
    @EnvironmentObject var dragPreview: SidebarDragPreview
    @ObservedObject private var dragging = Dragging.shared
    /// A narrow sidebar drops a column instead of shrinking every tile to a sliver.
    @WindowSidebarWidth private var sidebarWidth
    @State private var side: Landing.Band?

    var body: some View {
        let pinned = previewTabs
        if !pinned.isEmpty {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: Look.inset),
                                     count: SidebarWidth.favouriteColumns(pinned.count,
                                                                          width: sidebarWidth)),
                      spacing: Look.inset) {
                ForEach(pinned) { tab in
                    if tab.kind != .favourite {
                        slot
                    } else {
                        // Keep the native drag source mounted while its slot moves.
                        FavoriteTile(store: store, tab: tab)
                            .opacity(dragPreview.destination != nil && moving.contains(tab.id) ? 0 : 1)
                            .overlay {
                                if dragPreview.destination != nil && moving.contains(tab.id) { slot }
                            }
                            .transition(.tileGrow)
                    }
                }
            }
            .animation(Motion.reduced ? nil : Look.quick, value: pinned.map(\.id))
            .background(SidebarDragAnchor(preview: dragPreview, store: store, region: .favourites))
            // The grid sits an `inset` above the space row, not a row gap.
            .padding(.bottom, Look.inset - Look.rowGap)
            .contentShape(.rect)
            .onDrop(of: [.plainText, .url],
                    delegate: TabDrop(store: store, target: nil, into: .favourite,
                                      axis: .horizontal, extent: 0, marker: dropMarker, side: $side,
                                      favouritePreview: dragPreview))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Favourites")
            .accessibilityValue("\(pinned.count) pinned")
        } else if dragPreview.destination != nil {
            // The collapsed seam is sampled above the Space row before this expands.
            ZStack { Color.clear; slot }
                .frame(height: Look.tileHeight)
                .frame(maxWidth: .infinity)
                .background(SidebarDragAnchor(preview: dragPreview, store: store, region: .favourites))
                .padding(.bottom, Look.inset - Look.rowGap)
                .contentShape(.rect)
                .onDrop(of: [.plainText, .url],
                        delegate: TabDrop(store: store, target: nil, into: .favourite,
                                          axis: .horizontal, extent: 0, marker: dropMarker, side: $side,
                                          favouritePreview: dragPreview))
                .transition(.tileGrow)
                .accessibilityLabel("Add First Favourite")
        }
    }

    private var previewTabs: [Tab] {
        let favourites = store.tabs.filter { $0.kind == .favourite }.map(\.id)
        let incoming = moving
        return FavouriteLanding.previewIDs(favourites: favourites, incoming: incoming,
                                            index: dragPreview.destination?.index)
            .compactMap { id in store.tabs.first { $0.id == id } }
    }

    private var moving: [Tab.ID] {
        guard let id = dragging.tab else { return [] }
        return sidebarMoveTabs(dragging.tabs.isEmpty ? [id] : dragging.tabs, in: store)
    }

    private var slot: some View {
        RoundedRectangle(cornerRadius: Look.pillRadius)
            .fill(chromeTheme.selected.opacity(0.4))
            .overlay {
                RoundedRectangle(cornerRadius: Look.pillRadius)
                    .strokeBorder(Look.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            }
            .frame(height: Look.tileHeight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Shared visual surface, kept separate from the tile's native tooltip and drag targets.
package struct FavoriteTileBackground: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let selected: Bool
    let hovering: Bool
    let icon: NSImage?

    package init(selected: Bool, hovering: Bool, icon: NSImage?) {
        self.selected = selected; self.hovering = hovering; self.icon = icon
    }

    private var outlineColors: [Color] {
        let colors = FavoriteIconPalette.colors(for: icon).map { Color(nsColor: $0) }
        if colors.isEmpty { return [Look.inkPrimary, Look.inkPrimary] }
        return colors.count == 1 ? colors + colors : colors
    }

    @ViewBuilder package var body: some View {
        if Look.mac {
            MacFavoriteTile(selected: selected, hovering: hovering)
        } else {
            arcTile
        }
    }

    private var arcTile: some View {
        RoundedRectangle(cornerRadius: Look.pillRadius)
            .fill(selected ? chromeTheme.favoriteSelected : hovering ? chromeTheme.selected : chromeTheme.pillFill)
            .overlay {
                RoundedRectangle(cornerRadius: Look.pillRadius)
                    .strokeBorder(LinearGradient(colors: outlineColors,
                        startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 2)
                    .opacity(selected ? 0.9 : 0)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

private struct FavoriteTile: View {
    @Environment(\.sidebarDropMarker) private var dropMarker
    /// Not `@SidebarObserved`: see `TabRow`.
    @SliceObserved<SidebarRowSlice> var store: TabStore
    @EnvironmentObject var dragPreview: SidebarDragPreview
    @ObservedObject var tab: Tab
    @ObservedObject private var marks: SidebarRowMarks
    @State private var hovering = false
    /// True once the pointer has rested on the tile for `Look.goHomeBadgeDelay`, so a quick
    /// pass across the grid doesn't flash the go-home badge.
    @State private var lingering = false
    @State private var previewFocusRequested = false
    @StateObject private var favouriteHover = FavouritePreviewHover()
    @State private var side: Landing.Band?
    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.strip) private var strip
    @Environment(\.colorScheme) private var colorScheme
    @ScreenPref(TabRowGlyph.favouriteGoHomeKey) private var favouriteGoHome = true

    init(store: TabStore, tab: Tab) {
        _store = SliceObserved(wrappedValue: store)
        _tab = ObservedObject(wrappedValue: tab)
        _marks = ObservedObject(wrappedValue: store.rowMarks(for: tab.id))
    }

    var body: some View {
        let selected = marks.selected
        surface()
            .overlay(alignment: side == .after ? .trailing : .leading) {
                DropLine(on: side != nil, axis: .horizontal)
            }
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovering)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: lingering)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: selected)
            .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: tab.favicon)
            .inStrip(tab.id, strip)
            .modifier(TabArrivalFeedback(feedback: store.feedback, id: tab.id))
            .modifier(Feel02PressFeedback(enabled: store.renamingTab != tab.id))
            .lifted(tab.id)
            // The target reaches halfway across the grid gap on every side, so a click
            // just outside the drawn tile still lands on the nearest tile.
            .contentShape(.rect.inset(by: -Look.inset / 2))
            .onHover { hovering = $0 }
            .task(id: hovering) {
                lingering = false
                guard hovering, (try? await Task.sleep(for: Look.goHomeBadgeDelay)) != nil else { return }
                lingering = true
            }
            .onTapGesture { InteractionSounds.play(.press); store.selection.clear(); store.current = tab.id }
            .vaneKeyboardAction(enabled: store.renamingTab != tab.id, requestFocus: $previewFocusRequested,
                previewAction: {
                    guard let url = tab.homeURL ?? tab.currentURL, let service = FavouritePreviewService.resolve(url),
                          FavouritePreviews.enabled(service), store.renamingTab != tab.id, !Dragging.shared.active else { return }
                    favouriteHover.openForKeyboard()
                }) { store.selection.clear(); store.current = tab.id }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .tabTooltip(TidyTitles.title(for: tab), enabled: store.renamingTab == nil &&
                !((tab.homeURL ?? tab.currentURL).flatMap(FavouritePreviewService.resolve).map(FavouritePreviews.enabled) ?? false))
            .onDrag {
                dragPayload(tab, in: store, ghost: AnyView(SidebarTabSurface(store: store, tab: tab,
                    held: true, returnHovering: .constant(false), pr: nil, action: {})
                    .environment(\.colorScheme, colorScheme)), ghostWidth: width)
            } preview: {
                if store.sidebarDragPreview == nil || (store.selection.contains(tab.id) && store.selection.count > 1) {
                    surface(held: true).frame(width: max(1, width))
                        .environment(\.colorScheme, colorScheme)
                } else { Color.clear.frame(width: 1, height: 1) }
            }
            .onDrop(of: [.plainText, .url],
                    delegate: TabDrop(store: store, target: tab, into: .favourite,
                                      axis: .horizontal, extent: width, marker: dropMarker, side: $side,
                                      favouritePreview: dragPreview))

            .simultaneousGesture(TapGesture(count: 2).onEnded { store.renamingTab = tab.id })
            // One element per favourite, the way a tab reads: the title is the label, the
            // state is the value, and unpin/close are actions rather than hidden gestures.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TidyTitles.title(for: tab))
            // Its position moves with every tab opened or closed, which the tile itself
            // does not hear. See `TabRow`.
            .modifier(TabRowSpokenState(store: store, tab: tab, suffix: ""))
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityHint("Activate to show this tab. Rename and other commands are in Actions.")
            .accessibilityAction { store.selection.clear(); store.current = tab.id }
            // Only on a tile that has wandered — see `TabRow`, where the same action is
            // offered on the same terms.
            .accessibilityActions {
                if TabRowGlyph.showsGoHome(stays: tab.stays, atHome: tab.atHome, hovering: true) {
                    Button("Go back to pinned page") { store.goHome(tab.id) }
                }
            }
            .accessibilityAction(named: "Rename Tab") { store.renamingTab = tab.id }
            .accessibilityAction(named: "Unfavourite Tab") { store.toggleFavourite(tab.id) }
            .accessibilityAction(named: "Pin Tab") { store.move(tab.id, to: .pinned) }
            .accessibilityAction(named: "Close Tab") { store.close(tab.id) }
            .favouritePreview(tab: tab, store: store, hover: favouriteHover) { previewFocusRequested = true }
            .overlay(alignment: .topTrailing) {
                PeekBadge(source: tab.id).offset(x: Look.peekBadgeSize / 3)   // top flush with the tile, as Arc's
            }
    }

    private func surface(held: Bool = false) -> some View {
        let selected = marks.selected
        return Group {
            if !held && store.renamingTab == tab.id {
                // A tile has no title to edit in place, so the field takes the tile: the
                // icon comes back with the name it was given.
                RenameField(store: store, tab: tab, font: Look.text)
                    .padding(.horizontal, Look.rowInset)
            } else {
                TabIcon(tab: tab, size: Look.tileIcon)
                    .scaleEffect(hovering && !reduceMotion && !batterySaver.isActive ? 1.07 : 1)
            }
        }
            .frame(maxWidth: .infinity, minHeight: Look.tileHeight)
            // The open favourite stays brighter than hover, with its own artwork's colors
            // around the edge. The inset stroke preserves the tile's size and hit target.
            .background {
                FavoriteTileBackground(selected: selected, hovering: hovering, icon: tab.favicon)
            }
            // The same go-home a wandered pinned row wears, as a small badge in the corner
            // rather than in the icon's place: a tile *is* its icon, and trading that for an
            // arrow would leave nothing on screen saying which favourite you are about to
            // send home. The badge stays clear of the tile's middle, where clicks open it.
            .overlay(alignment: .topTrailing) {
                if favouriteGoHome, TabRowGlyph.showsGoHome(stays: tab.stays, atHome: tab.atHome,
                                                            hovering: lingering) {
                    GoHomeGlyph(store: store, tab: tab, badge: true).padding(Look.goHomeBadgeInset)
                }
            }
    }
}

/// Everything a tab row says with a picture, a position or a colour instead of words.
@MainActor private func tabState(_ tab: Tab, at place: SidebarRowOutline.Place, in store: TabStore) -> String {
    var bits: [String] = []
    if let i = place.position {
        bits.append("tab \(i + 1) of \(place.count)")
    }
    switch tab.kind {
    case .favourite: bits.append("favourite")
    case .pinned:
        bits.append("pinned")
        // The indent is the only thing on screen that says a tab is inside a folder, and an
        // indent is not something VoiceOver can read out.
        if let folder = place.folder {
            bits.append("in \(folder.name)")
            // The secondary line belongs to the same VoiceOver element: a row reads as one
            // element, so what it means belongs here rather than as a second thing to find.
            if folder.live != nil, let url = store.rowURL(tab.id.uuidString),
               let pr = LiveFoldersState.shared(for: store.profileID).row(of: url, in: folder) {
                if !pr.author.isEmpty { bits.append("by " + pr.author) }
                bits.append(pr.state.says(folder.live?.noun ?? "pull request").lowercased())
                if let checks = pr.checks { bits.append(checks.says) }
            }
        }
    case .today:
        // The same indent, saying the same thing, in the section a tidy's folders live in.
        if let folder = place.folder {
            bits.append("in \(folder.name)")
        }
    }
    if tab.inMeetCall { bits.append("in a Google Meet call") }
    if TabAudio.isMuted(tab) { bits.append("muted") } else if tab.audible { bits.append("playing audio") }
    if store.extensions.debugger.session(on: tab.id) != nil { bits.append("controlled by an extension") }
    if tab.needsRecovery { bits.append("paused after an unexpected stop, select to recover") }
    else if tab.sidebarSleeping { bits.append("sleeping") }
    else { bits.append(tab.loading ? "loading" : "loaded") }
    return bits.joined(separator: ", ")
}

// MARK: Drag and drop

/// The row a drag last carried, with a count that changes every time one ends. A drop that
/// changes nothing leaves that row's SwiftUI drag gesture unable to start again until the
/// row is drawn anew. Every row reads this, so each drag's end redraws the rows once; its
/// own object, so they are not redrawn by everything else a drag publishes mid-flight.
@MainActor final class DragRelease: ObservableObject {
    static let shared = DragRelease()
    @Published private(set) var last: (tab: Tab.ID, count: Int)?
    func note(_ tab: Tab.ID) { last = (tab, (last?.count ?? 0) + 1) }
    func count(for tab: Tab.ID) -> Int { last.flatMap { $0.tab == tab ? $0.count : nil } ?? 0 }
}

/// Which side of its target a drop will land on.
/// The tab being dragged, for the whole app. An internal drop reads the identity here
/// rather than round-tripping the item provider — which is
/// asynchronous, and would leave `dropUpdated` unable to say whether this is one of ours.
/// Observable so every drop line goes out the moment the drop lands: SwiftUI does not send
/// `dropExited` to the target that performed the drop, and a line left behind read as a
/// second, phantom favourite.
/// Not private: `SidebarDrop` in TabActions.swift has to stand aside while one of these
/// is in flight, and a footer dot in SpacesUI.swift has to know a tab is what is being
/// dropped on it.
@MainActor final class Dragging: ObservableObject {
    static let shared = Dragging()
    static let tabType = UTType(exportedAs: "io.github.notnaki.vane.dragged-tab")
    @Published var session = UUID()
    @Published var tab: Tab.ID? { didSet { if tab != nil { session = UUID() }; watch() } }

    /// A folder row being dragged among the pinned rows. Never both at once — a drag is one
    /// thing — but two fields rather than an enum keeps every existing `dragging.tab` read
    /// meaning exactly what it did.
    @Published var folder: Folder.ID? { didSet { if folder != nil { session = UUID() }; watch() } }
    /// Dragging one row of a multi-select drags the whole selection. Empty for an ordinary
    /// one-tab drag, so `tab` — the row actually grabbed, and the one the drag preview and
    /// every existing reader is about — keeps meaning exactly what it did.
    @Published var tabs: [Tab.ID] = []
    /// Picked up by a split pane's strip: the pane alone moves, not its whole split.
    @Published var fromPane = false
    /// Whether one of ours is in flight at all, which is what the drop lines and the
    /// sidebar's catch-all delegate care about.
    var active: Bool { tab != nil || folder != nil }

    /// Dim the source while AppKit carries a ghost; leave its geometry and drop target intact.
    func lifted(_ id: Tab.ID) -> Bool { tab == id && tabs.count <= 1 }

    /// What is being dragged, and the end of the drag in the same breath. Every
    /// `performDrop` calls this first: a delegate that reads the flag and then *refuses*
    /// the drop leaves the drag running forever, and a drag that never ends makes
    /// `SidebarDrop` stand aside from every later url and file drop.
    ///
    func take(animated: Bool = true) -> (tab: Tab.ID?, folder: Folder.ID?) {
        defer { end(animated: animated) }
        return (tab, folder)
    }

    func takeAll() -> (tabs: [Tab.ID], folder: Folder.ID?) {
        defer { end() }
        return (tabs.isEmpty ? [tab].compactMap { $0 } : tabs, folder)
    }

    /// `animated: false` for a drop that has already drawn where everything lands — a pane
    /// reordered in its split — so nothing slides or fades in a second time.
    func end(animated: Bool = true) {
        if let tab { DragRelease.shared.note(tab) }
        leaveSplitHover(nil)
        let clear = {
            self.tab = nil; self.folder = nil; self.tabs = []; self.fromPane = false
            self.rowGhost = nil; self.rowGhostWidth = nil
            self.sourcePreview?.finishSource()
            self.sourcePreview = nil
        }
        if animated { Motion.list(clear) } else { clear() }
    }

    /// Hovering never changes the store, so cancellation only clears the drag feedback.
    func cancel() { end() }

    /// Arc's split drop without ⌥: resting on the middle of a row for this long offers a
    /// split there. Passing over rows on the way to a gap never does, so reordering stays a
    /// plain reorder.
    static let splitDwell: TimeInterval = 0.5
    /// How far the pointer may drift and still be resting.
    static let splitRestSlop: CGFloat = 4
    private var splitHover: (target: Tab.ID, since: Date, at: CGPoint)?
    private var splitTimer: Timer?
    private var splitRetrack: (@MainActor () -> Void)?

    /// Whether the pointer has rested on the middle of `target` long enough to split there.
    /// The clock (re)starts whenever the pointer reaches a new target or moves on before
    /// the split is offered, and
    /// calls `retrack` when it runs out, since AppKit sends no update while the pointer is
    /// still; `retrack` is always the latest call's, at the pointer's resting place. Nil
    /// clears the clock.
    func splitReady(over target: Tab.ID?, at location: CGPoint = .zero,
                    retrack: @escaping @MainActor () -> Void) -> Bool {
        guard let target else { leaveSplitHover(nil); return false }
        splitRetrack = retrack
        if let hover = splitHover, hover.target == target {
            // Once offered, the split stays while the pointer is on the row's middle, so
            // moving to its other half picks that side rather than starting over.
            if Date().timeIntervalSince(hover.since) >= Self.splitDwell - 0.02 { return true }
            if hypot(hover.at.x - location.x, hover.at.y - location.y) <= Self.splitRestSlop { return false }
        }
        leaveSplitHover(nil)
        splitRetrack = retrack
        splitHover = (target, Date(), location)
        let timer = Timer(timeInterval: Self.splitDwell, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.splitRetrack?() }
        }
        // Drag tracking runs the loop in its own mode.
        RunLoop.main.add(timer, forMode: .common)
        splitTimer = timer
        return false
    }

    /// Stops the clock for `target`, or for whichever row has it when nil. A row's exit can
    /// arrive after the next row's entry, and must not stop that row's clock.
    func leaveSplitHover(_ target: Tab.ID?) {
        guard target == nil || splitHover?.target == target else { return }
        splitTimer?.invalidate()
        splitTimer = nil
        splitHover = nil
        splitRetrack = nil
    }

    /// The other end of a drag that no `performDrop` ever sees: released on the desktop, on
    /// the sidebar's bare ground, or in the middle of the page card, where the answer is "not
    /// here" rather than a drop. The flag it leaves behind is not cosmetic — `SplitDropWell`
    /// mounts a real dragging destination over the whole page while it is set.
    ///
    /// ponytail: a mouse-up monitor rather than an `NSDraggingSource` conformance, which
    /// would mean owning the drag session instead of `.onDrag`. Cleared on the *next* turn of
    /// the run loop, because the drop AppKit is about to deliver still has to be able to read
    /// what is being dragged. Ceiling: a drag ended by anything but the button coming up — a
    /// Space switch, say — still waits for the next mouse-up.
    private var monitors: [Any] = []
    var rowGhost: AnyView?
    var rowGhostWidth: CGFloat?
    /// Keep the source preview alive even if a peeked sidebar collapses during tracking.
    var sourcePreview: SidebarDragPreview?
    weak var favouriteTarget: SidebarDragPreview?
    @Published private(set) var favouriteGhostWidth: CGFloat?

    func favouriteShape(_ width: CGFloat?, from target: SidebarDragPreview) {
        if let width {
            favouriteTarget = target
            if favouriteGhostWidth != width { favouriteGhostWidth = width }
        } else if favouriteTarget === target {
            favouriteTarget = nil
            favouriteGhostWidth = nil
        }
    }

    private func watch() {
        guard active else {
            monitors.forEach(NSEvent.removeMonitor)
            monitors = []
            return
        }
        guard monitors.isEmpty else { return }
        let local = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseUp, .keyDown]) { [weak self] event in
            if event.type == .leftMouseUp || event.keyCode == 53 {
                MainActor.assumeIsolated { self?.cancelAfterTracking() }
            }
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated { self?.cancelAfterTracking() }
        }
        monitors = [local, global].compactMap { $0 }
    }

    /// The button is up but the drag is still ours: AppKit's drag session can swallow the
    /// mouse-up before either monitor sees it, and the ghost then stays on the cursor.
    /// Polled from the ghost's tracking tick. SwiftUI delivers a drop a little after the
    /// button comes up, so the drop gets `releaseGrace` to end the drag itself first;
    /// only a drag nobody received is cancelled.
    func endIfReleased() {
        guard active, !releasePending, NSEvent.pressedMouseButtons & 1 == 0 else { return }
        releasePending = true
        let ending = session
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseGrace) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.active, self.session == ending else { self.releasePending = false; return }
                self.cancelAfterTracking()
            }
        }
    }
    static let releaseGrace: TimeInterval = 0.4
    private var releasePending = false

    private func cancelAfterTracking() {
        let ending = session
        // Dispatch's main queue also runs inside AppKit's drag tracking loop. Default
        // mode resumes after the destination has received its drop, so cleanup cannot
        // erase the identity while SwiftUI is still delivering it.
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releasePending = false
                guard self.active, self.session == ending else { return }
                self.cancel()
            }
        }
    }
}

/// ponytail: `.onDrag`/`.onDrop` with a delegate rather than `.draggable`/`.dropDestination`.
/// The Transferable pair cannot say which side of the target the pointer is on, so it can
/// only ever drop *onto* a tab, never before or after it; this one gets the location.
@MainActor func dragPayload(_ tab: Tab, in store: TabStore,
                                    ghost: AnyView? = nil,
                                    ghostWidth: CGFloat? = nil, fromPane: Bool = false) -> NSItemProvider {
    // Published on the next turn, not now: a state change inside the drag's own start
    // re-renders the row under the pointer, and SwiftUI drops the drag with it.
    let id = tab.id
    let sourcePreview = store.sidebarDragPreview
    Dragging.shared.session = UUID()
    // A pane's strip carries that pane alone, never the sidebar's selection.
    let set = !fromPane && store.selection.contains(id) ? store.selectedTabs.map(\.id) : []
    // All of it set, so a flag left behind by a drag that ended outside any of our targets —
    // dropped on the desktop, say, where no `performDrop` ever runs — is cleared by the
    // next drag rather than outliving the session.
    DispatchQueue.main.async {
        Motion.list {
            Dragging.shared.sourcePreview?.finishSource()
            Dragging.shared.sourcePreview = sourcePreview
            sourcePreview?.prepareSource(in: store)
            Dragging.shared.rowGhost = ghost
            Dragging.shared.rowGhostWidth = ghostWidth
            Dragging.shared.tab = id
            Dragging.shared.folder = nil
            Dragging.shared.tabs = set
            // In the same turn as `tab`, so a pane carried by its strip empties as it lifts.
            Dragging.shared.fromPane = fromPane
        }
        sourcePreview?.refresh()
    }
    // Internal targets read Dragging's identity; external targets get a usable link in
    // either URL or text form. An Easel's profile-local address stays inside Vane.
    let url = tab.currentURL.flatMap { EaselAddress.boardID($0) == nil ? $0 : nil }
    let provider = NSItemProvider(object: (url?.absoluteString ?? id.uuidString) as NSString)
    provider.registerDataRepresentation(forTypeIdentifier: Dragging.tabType.identifier,
                                        visibility: .ownProcess) { completion in
        completion(Data(id.uuidString.utf8), nil)
        return nil
    }
    if let url {
        provider.registerObject(url as NSURL, visibility: .all)
    }
    return provider
}

/// A split is one visible row. Commit all of its regular panes together, while a
/// favourite tile remains independent as documented by `leadPane`.
@MainActor func sidebarMoveTabs(_ rows: [Tab.ID], in store: TabStore) -> [Tab.ID] {
    // A pane carried out by its strip is that pane alone (`landTabs` takes it out of its split).
    if Dragging.shared.fromPane { return rows }
    let ids = Set(rows.flatMap { id -> [Tab.ID] in
        guard store.tabs.first(where: { $0.id == id })?.kind != .favourite,
              let split = store.split(containing: id) else { return [id] }
        return store.tabs.filter { split.contains($0.id) && $0.kind != .favourite }.map(\.id)
    })
    return store.tabs.filter { ids.contains($0.id) }.map(\.id)
}

/// `sidebarMoveTabs` for a drop that commits. A pane carried by its strip leaves its split
/// first, alone; `fromPane` is read before `takeAll`, which clears it.
@MainActor func landTabs(_ rows: [Tab.ID], fromPane: Bool, in store: TabStore) -> [Tab.ID] {
    guard fromPane else { return sidebarMoveTabs(rows, in: store) }
    rows.forEach { store.dropPane($0) }
    return rows
}

/// The 2pt line a drop will land on, at one edge of its target. `on` is the target's own
/// hover state; the line also needs a live drag, so a stale state cannot leave it behind.
struct DropLine: View {
    let on: Bool
    let axis: Axis
    var target: String? = nil
    @Environment(\.sidebarDropMarker) private var marker
    @ObservedObject private var dragging = Dragging.shared

    var body: some View {
        Rectangle().fill(Color.white)
            .frame(width: axis == .horizontal ? Look.dropLine : nil,
                   height: axis == .vertical ? Look.dropLine : nil)
            // Vertical rows contribute their geometry to one persistent sidebar marker.
            .opacity(marker != nil && target != nil ? 0 : (on && dragging.active ? 1 : 0))
            .animation(Motion.reduced ? nil : Look.quick, value: on && dragging.active)
            .background {
                // Report just the active gap directly across hosting roots. A shared
                // preference reader otherwise walks every row during window layout,
                // even when every conditional writer is empty.
                if on && dragging.active, let target, let marker {
                    GeometryReader { geometry in
                        NativeSidebarMarkerRelay(marker: marker,
                            rect: CGRect(origin: .zero, size: geometry.size),
                            target: target, session: dragging.session)
                    }
                }
            }
            .allowsHitTesting(false)
    }
}

/// Keep the source slot dimmed while the native drag preview follows the pointer.
private struct Lifted: ViewModifier {
    let id: Tab.ID
    @ObservedObject private var dragging = Dragging.shared

    func body(content: Content) -> some View {
        content.opacity(dragging.lifted(id) ? Look.lifted : 1)
    }
}

/// A split's row: the panes as pills in one row-height container, sharing its width. The
/// pane you are in is the lighter pill, and clicking any of them shows the split with that
/// pane focused — which is the only reason the row has more than one thing in it.
///
/// ponytail: equal widths rather than widths from the titles. A row whose columns move as
/// pages load their titles is a row you cannot aim at, and four panes have to fit a sidebar
/// either way, so the truncation is the answer at every count.
struct PaneStrip: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.spaceChromeTheme) private var chromeTheme
    /// Passed in rather than read from the environment, as `SpaceMenu`'s is: this is also
    /// built for the drag preview, which AppKit renders outside the view hierarchy, and a
    /// missing `@EnvironmentObject` there is a crash rather than a blank row.
    let store: TabStore
    let split: Split
    let panes: [Tab]
    let selected: Bool
    let ticked: Bool
    /// The ghost includes the same controls and frozen hover fill as the source row.
    var held = false
    var previewPRs: [UUID: GitHub.Row]? = nil
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.ghostTileMorph) private var morph

    /// Arc's split row. At rest: the titles side by side with a hairline between, no fills.
    /// Showing (the split is on screen): each pane a pill of its own. Under the pointer a
    /// row at rest offers one × for the whole split; a showing row offers each pill its own
    /// ×, up to three panes — four are too narrow, and close one at a time from the page.
    var body: some View {
        let hover = held || hovering
        let fade = 1 - (morph?.progress ?? 0)
        HStack(spacing: 0) {
            HStack(spacing: selected ? Look.paneGap * fade : 0) {
                ForEach(Array(panes.enumerated()), id: \.element.id) { i, pane in
                    if i > 0 && !selected {
                        Rectangle().fill(Look.hairline)
                            .frame(width: 1, height: Look.rowIcon)
                            .opacity(fade)
                    }
                    PanePill(store: store, tab: pane, active: pane.id == split.activeTab,
                             index: i, of: panes.count, held: held, previewing: previewPRs != nil,
                             pilled: selected, closable: selected && hover && panes.count < 4)
                        .environment(\.livePR, presentation(of: pane))
                }
            }
            trailing(hover: hover)
                .opacity(fade)
                .frame(width: morph.map { _ in 0 })
                .clipped()
        }
        .padding(Look.paneInset)
        .frame(height: morph?.height ?? Look.rowHeight)
        .background(fill.opacity(fade), in: .rect(cornerRadius: Look.pillRadius))
        .background {
            if let morph {
                FavoriteTileBackground(selected: selected, hovering: true,
                                       icon: panes.first { $0.id == split.activeTab }?.favicon)
                    .opacity(morph.progress)
            }
        }
        .hairline(radius: Look.pillRadius, ticked && selected
                  ? chromeTheme.selectedEdge.opacity(fade) : .clear)
        // Hover fades; selection does not. The row's highlight lands with the page, and
        // pills that eased in after it read as the row lagging the switch.
        .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: hovering)
        .contentShape(.rect)
        .searchGatedHover($hovering, enabled: isEnabled)
        .onChange(of: isEnabled) { _, enabled in if !enabled { hovering = false } }
        .onTapGesture { store.focusPane(split.activeTab) }
        .environment(\.rowHovering, isEnabled && hover)
    }

    /// The speaker of whichever pane is making the noise, an extension's glyph, and — on a
    /// row at rest, under the pointer — the × that closes the whole split.
    @ViewBuilder private func trailing(hover: Bool) -> some View {
        HStack(spacing: 0) {
            ExtensionDebuggerRowGlyph(debugger: store.extensions.debugger, tabs: panes.map(\.id))
            if let voice = panes.first(where: { $0.audible || TabAudio.isMuted($0) }) {
                Button { TabAudio.toggleMute(voice) } label: {
                    Image(systemName: TabAudio.isMuted(voice) ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(Look.rowGlyph)
                        .rowTarget()
                }
                .vaneTooltip(TabAudio.isMuted(voice) ? "Unmute Tab" : "Mute Tab")
                .accessibilityLabel(TabAudio.isMuted(voice) ? "Unmute \(voice.title)" : "Mute \(voice.title)")
            }
            let closesAll = !selected && hover && !held
            SplitCloseButton(size: Look.rowTarget) { store.closeSplit(split) }
            .vaneTooltip("Close Split View")
            .accessibilityLabel("Close Split View")
            .frame(width: closesAll ? Look.rowTarget : 0, alignment: .trailing)
            .clipped()
            .opacity(closesAll ? 1 : 0)
            .allowsHitTesting(closesAll)
            .disabled(!closesAll)
            .accessibilityHidden(!closesAll)
        }
        .buttonStyle(TactileButtonStyle())
        .foregroundStyle(Look.inkSecondary)
    }

    /// A split can mix a live PR with unrelated pages. Each pane owns its own icon metadata.
    private func presentation(of tab: Tab) -> GitHub.Row? {
        if let previewPRs { return previewPRs[tab.id] }
        guard let folder = store.pins.folder(holding: tab.id.uuidString),
              folder.live != nil, let url = store.rowURL(tab.id.uuidString) else { return nil }
        return LiveFoldersState.existing(for: store.profileID)?.row(of: url, in: folder)
    }

    /// The container wears the row's own states, exactly as `SidebarRow` does.
    private var fill: Color {
        selected || ticked ? chromeTheme.selected : (held || hovering ? chromeTheme.hovered : .clear)
    }
}

/// A split row's ×, with the square a tab row's × lights under the pointer.
private struct SplitCloseButton: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: size, height: size)
                .background {
                    RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                        .fill(hovering ? chromeTheme.controlFill : .clear)
                }
                .contentShape(.rect)
        }
        .buttonStyle(TactileButtonStyle())
        .foregroundStyle(Look.inkSecondary)
        .onHover { hovering = $0 }
        .onDisappear { hovering = false }
        .animation(reduceMotion || Motion.reduced ? nil : Look.quick, value: hovering)
    }
}

/// One pane of a split, in the strip. Its own element for VoiceOver, because a pane is a
/// page you can go to and a row with four of them is four places, not one.
private struct PanePill: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    /// See `PaneStrip`: handed in, because this is drawn in the drag preview too.
    @ObservedObject var store: TabStore
    @ObservedObject var tab: Tab
    let active: Bool
    let index: Int
    let of: Int
    var held = false
    var previewing = false
    /// The split is on screen: the pane is a pill of its own rather than a title in a row.
    var pilled = true
    /// Its own ×, which closes this pane's tab.
    var closable = false
    @Environment(\.ghostTileMorph) private var morph

    var body: some View {
        HStack(spacing: Look.rowSpacing * (1 - (morph?.progress ?? 0))) {
            TabIcon(tab: tab, size: Look.rowIcon).opacity(morph == nil ? 1 : 0)
                .frame(width: Look.rowIcon * (1 - (morph?.progress ?? 0)))
            if !previewing && !held && store.renamingTab == tab.id {
                RenameField(store: store, tab: tab)
            } else {
                Text(TidyTitles.title(for: tab))
                    .font(Look.rowTitle)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(Look.inkPrimary)
                    .opacity(1 - (morph?.progress ?? 0))
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            if closable {
                SplitCloseButton(size: Look.rowHeight - Look.paneInset * 4) { store.close(tab.id) }
                    .padding(.leading, -Look.paneInset)
                    .vaneTooltip("Close Pane", shortcut: "⌘W")
                .accessibilityLabel("Close pane " + TidyTitles.title(for: tab))
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Look.paneInset * (1 - (morph?.progress ?? 0)))
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: (morph?.height ?? Look.rowHeight) - Look.paneInset * 2)
        // The pane being looked at is the lighter one; the rest are a step quieter, so the
        // row says which page the card is showing without a second mark to read.
        .background((pilled ? (active ? chromeTheme.selected : chromeTheme.hovered) : .clear)
                        .opacity(1 - (morph?.progress ?? 0)),
                    in: .rect(cornerRadius: Look.panePillRadius))
        .overlay {
            if let morph {
                GeometryReader { geometry in
                    let start = Look.paneInset + Look.rowIcon / 2
                    TabIcon(tab: tab, size: Look.rowIcon)
                        .position(x: start + (geometry.size.width / 2 - start) * morph.progress,
                                  y: geometry.size.height / 2)
                }
            }
        }
        .contentShape(.rect)
        .onTapGesture { store.focusPane(tab.id) }
        .vaneKeyboardAction(enabled: !previewing && !held && store.renamingTab != tab.id,
                            radius: Look.panePillRadius) { store.focusPane(tab.id) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { store.renamingTab = tab.id })
        .tabTooltip(TidyTitles.title(for: tab), enabled: store.renamingTab == nil && !held && !previewing,
                    preview: tab, in: store)
        // No menu of its own: right-clicking anywhere on the row is the split's menu, whose
        // Tab Options hold each pane's, as in Arc.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(TidyTitles.title(for: tab))
        .accessibilityValue("Pane \(index + 1) of \(of)" + (active ? ", showing" : ""))
        .accessibilityAddTraits(active ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Activate to show this pane. Rename is available in Actions.")
        .accessibilityAction { store.focusPane(tab.id) }
        .accessibilityAction(named: "Rename Tab") { store.renamingTab = tab.id }
    }
}

extension View {
    /// A row that lifts out of the list while it is being dragged.
    func lifted(_ id: Tab.ID) -> some View { modifier(Lifted(id: id)) }
}

/// One drop target for a tile, a row and the empty grid. `target` nil is the placeholder,
/// which simply moves the tab into `into`. The side is the part of the target the pointer is
/// in — left/right across `extent` for a tile, nearest gap for an ordinary row drag of
/// `Look.rowHeight` for a row — and is published through `side` so the target can draw its
/// line before the button is released. The middle band, offered once the pointer rests there
/// (or at once with ⌥), publishes `half`: which side of it the split will open on.
struct TabDrop: DropDelegate {
    let store: TabStore
    let target: Tab?
    /// Which section this target is in. With a `target` it is the target's own kind and is
    /// unused; with none it is the empty section's, and is what the drop moves the tab into.
    let into: TabKind
    /// The whitespace below Today appends at the root rather than taking tabs at its head.
    var atEnd = false
    let axis: Axis
    /// How wide the target is across: a tile's width, and a row's — which is what says which
    /// half of the row a split was dropped on. Zero for the placeholders, which have no
    /// halves at all.
    let extent: CGFloat
    /// Extra hit area covering half of the gap above and below this row.
    var verticalInset: CGFloat = 0
    var marker: SidebarDropMarker? = nil
    var markerTarget: String? = nil
    @Binding var side: Landing.Band?
    /// Which half of the row the pointer is in while it is offering a split, so the row can
    /// show the side the dragged tab will take before the button comes up. A plain
    /// `Binding` rather than a `@Binding` property: only a strip row has a half to draw, and
    /// every other target of this delegate would have to pass `.constant(nil)` by hand.
    var half: Binding<Landing.Side?> = .constant(nil)
    /// Whether the window reads right to left, in which case the leading pane is drawn on
    /// the right and the two halves of the row mean the opposite sides. See `Landing.side`.
    var rtl = false
    var favouritePreview: SidebarDragPreview? = nil

    func validateDrop(info: DropInfo) -> Bool {
        // A folder lands among the rows of either section that has folders — its own, which
        // is a reorder, or the other one, which pins it or un-pins it whole. The favourites
        // grid has nowhere to draw a folder row, and refuses rather than dropping one where
        // it cannot be seen.
        if let dragged = Dragging.shared.folder {
            guard !atEnd, let shape = TabStore.shape(of: target?.kind ?? into) else { return false }
            return store.canDrag(folder: dragged, into: shape)
        }
        // The dragged row's own slot takes the drop too, and answers "nothing to do".
        // Accept it as a no-op rather than forwarding the drop to the view underneath.
        return Dragging.shared.tab != nil || acceptsLink(info)
    }
    func dropEntered(info: DropInfo) { track(info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard Dragging.shared.active else {
            guard acceptsLink(info) else { return DropProposal(operation: .cancel) }
            side = info.location.x > extent / 2 ? .after : .before
            return DropProposal(operation: .copy)
        }
        track(info)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) {
        side = nil
        half.wrappedValue = nil
        if let target { Dragging.shared.leaveSplitHover(target.id) }
    }

    func performDrop(info: DropInfo) -> Bool {
        if acceptsLink(info) {
            let after = info.location.x > extent / 2
            side = nil
            TabActions.favouriteDropped(info.itemProviders(for: [.url]), in: store,
                                        beside: target?.id, after: after)
            return true
        }
        return performDrop(at: info.location, splitting: splitting(at: info.location))
    }

    private func acceptsLink(_ info: DropInfo) -> Bool {
        !Dragging.shared.active && into == .favourite
            && !info.hasItemsConforming(to: [Dragging.tabType])
            && !info.hasItemsConforming(to: [.fileURL])
            && info.hasItemsConforming(to: [.url])
    }

    func performDrop(at location: CGPoint, splitting: Bool = false) -> Bool {
        store.feedback.withoutArrivalHighlight {
            commitDrop(at: location, splitting: splitting)
        }
    }

    private func commitDrop(at location: CGPoint, splitting: Bool) -> Bool {
        let preview = favouritePreview ?? store.sidebarDragPreview
        preview?.refresh()
        let favouriteDestination = preview?.destination
        let offer = place(location, splitting: splitting)

        let where_ = offer?.band
        let after = where_ == .after
        side = nil
        half.wrappedValue = nil
        // End the drag before any branch can refuse it, so feedback cannot outlive release.
        let fromPane = Dragging.shared.fromPane
        let (dragged, folder) = Dragging.shared.takeAll()
        if let folder {
            guard let shape = TabStore.shape(of: target?.kind ?? into),
                  store.canDrag(folder: folder, into: shape) else { return false }
            // A row to be beside, or — on the space's name, the divider and the New Tab row —
            // the section itself, which takes the folder at the end of Pinned or the head of
            // Today, where a tab crossing the same divider lands.
            if let target {
                store.move(folder: folder, next: target.id.uuidString, after: after, in: shape)
            } else {
                store.move(folder: folder, to: shape)
            }
            return true
        }
        guard !dragged.isEmpty else { return false }
        if let destination = favouriteDestination {
            store.dropInFavourites(dragged, at: destination.index, fromPane: fromPane)
            return true
        }
        if let target, dragged.contains(target.id) { return true }

        defer {
            if let id = dragged.first,
               let landed = store.tabs.first(where: { $0.id == id }), landed.kind != .today {
                store.feedback.arrived(id)
            } else {
                InteractionSounds.play(.snap)
            }
        }
        defer { store.selectionLanded(dragged, in: target?.kind ?? into) }
        guard let where_ else { return true }
        // Arc's "drop a tab on a tab": the two go side by side. `addPane` is the same door
        // ⌃⇧= and a drop on the page card use, so the four-pane ceiling and the thing it
        // says when you reach it are written down once.
        if where_ == .onto, let target {
            // Back to front on the trailing side: every tab of a run joins immediately after
            // the anchor, so the first one placed ends up last. On the leading side each in
            // turn joins in front of the anchor and so behind the one before it, which is
            // already the order they were drawn in.
            for id in offer?.half == .leading ? dragged : dragged.reversed() {
                // A split draws one row, at its lead pane's place, so a pane from the other
                // section would be a row in two lists. It joins the target's section first.
                if store.tabs.first(where: { $0.id == id })?.kind != target.kind {
                    store.drop(id, onto: target.id, after: true)
                }
                // Which half of the row it was let go on says which side of the target the
                // pane opens on.
                store.addPane(id, beside: target.id, side: offer?.half ?? .trailing)
            }
            return true
        }
        // A pane carried out by its strip leaves its split; a sidebar row carries the split.
        let moving = landTabs(dragged, fromPane: fromPane, in: store)
        if target == nil {
            store.dropAtSectionRoot(moving, into: into, atEnd: atEnd)
            return true
        }
        // A dropped selection lands as a run in the order its rows were drawn. Dropping
        // *before* the target means each next tab goes after the one just placed, so the run
        // keeps its order instead of arriving inside out.
        var anchor = target
        for id in moving {
            guard let here = anchor else { store.move(id, to: into); continue }
            // A tab dropped onto itself — the target's own row was in the selection — is
            // already where it belongs; it still becomes the anchor for the rest of the run.
            if id != here.id { store.drop(id, onto: here.id, after: after || id != moving.first) }
            anchor = store.tabs.first { $0.id == id } ?? here
        }
        return true
    }

    /// Hover feedback and release resolve the same destination from the pointer location.
    private struct Offer {
        var band: Landing.Band
        /// Which side of the target a split would open on — only ever set for `.onto`.
        var half: Landing.Side?
    }

    /// What this row is offering the pointer, or nil for nothing at all. A tile in the
    /// favourites grid has two halves and no middle — a row of icons has nothing to split.
    private func place(_ location: CGPoint, splitting: Bool) -> Offer? {
        // A row being carried is not a destination for its own selection.
        if let target, target.id == Dragging.shared.tab || Dragging.shared.tabs.contains(target.id) {
            return Offer(band: Landing.band(y: location.y - verticalInset,
                                            height: Look.rowHeight))
        }
        guard axis == .vertical, let target else {
            // Section headings and dividers are real root insertion targets, including
            // a tab already in that section that is moving to its first or last slot.
            return Offer(band: location.x > extent / 2 ? .after : .before)
        }
        let band = Landing.band(y: location.y - verticalInset, height: Look.rowHeight,
                                splitting: splitting && Dragging.shared.folder == nil)
        if band == .onto {
            // Arc opens the split on the side you dropped on: the left half of the row puts
            // the dragged tab left (or on top, stacked), the right half puts it right.
            // A row with no room for a split stays a plain gap, so resting there still reorders.
            guard canSplit(with: target) else {
                return Offer(band: Landing.band(y: location.y - verticalInset, height: Look.rowHeight))
            }
            return Offer(band: .onto,
                         half: Landing.side(x: location.x, width: extent, rtl: rtl))
        }
        // A gap adjacent to the source is still a valid destination. Keeping its marker
        // visible avoids blinking as the pointer passes through the original position.
        return Offer(band: band)
    }

    /// Whether dropping onto this row would make a split anyone wants. A full one has no
    /// room; a pane of the dragged tab's own split is already beside it.
    private func canSplit(with target: Tab) -> Bool {
        guard Dragging.shared.folder == nil, let id = Dragging.shared.tab else { return false }
        if store.split(containing: id)?.contains(target.id) == true { return false }
        let panes = store.split(containing: target.id)?.tabs.count ?? 1
        let coming = max(Dragging.shared.tabs.count, 1)
        return Landing.roomToSplit(panes: panes) >= coming
    }

    private func track(_ info: DropInfo) {
        trackHover(at: info.location, splitting: splitting(at: info.location))
    }

    /// ⌥ offers a split at once; otherwise the pointer has to rest on the row's middle for
    /// `Dragging.splitDwell` first, as in Arc.
    private func splitting(at location: CGPoint) -> Bool {
        if NSEvent.modifierFlags.contains(.option) { return true }
        let middle = axis == .vertical && Dragging.shared.folder == nil
            && Landing.band(y: location.y - verticalInset, height: Look.rowHeight, splitting: true) == .onto
        return Dragging.shared.splitReady(over: middle ? target?.id : nil, at: location) {
            guard Dragging.shared.active else { return }
            trackHover(at: location, splitting: splitting(at: location))
        }
    }

    /// Preview only: keep the original order and section until release.
    func trackHover(at location: CGPoint, splitting: Bool = false) {
        if into != .favourite, let preview = store.sidebarDragPreview {
            preview.refresh()
            if preview.destination != nil {
                side = nil
                half.wrappedValue = nil
                marker?.offer(nil, session: Dragging.shared.session)
                return
            }
        }
        let offer = place(location, splitting: splitting)
        // Gaps tap from the drawn line (`SidebarDropMarker`); a split offer has no line.
        if offer == nil { TrackpadHaptics.snap(to: nil) }
        if offer?.band == .onto { TrackpadHaptics.snap(to: "onto-\(target?.id.uuidString ?? "")-\(String(describing: offer?.half))") }

        side = offer?.band
        half.wrappedValue = offer?.half
        marker?.offer(offer == nil || offer?.band == .onto ? nil : markerTarget,
                      session: Dragging.shared.session)
    }
}

// MARK: - Spaces

/// The space's name at the head of the list, the way Arc labels the tabs below it. Also the
/// right-click target for everything a space can be: its icon, its name, its colour and the
/// profile it belongs to.
private struct SpaceRow: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.sidebarDropMarker) private var dropMarker
    @ChromeObserved var store: TabStore
    /// Another window renaming or re-iconing this Space publishes only here.
    @ProfileChromeObserved private var profiles = ProfileManager.shared
    @State private var icons = false
    @State private var theme = false
    @State private var live = false
    /// The Space its popovers and sheet were opened on. They close with that Space, in the
    /// same update as the switch: never showing the next Space's icons or colours.
    @State private var openedOn: UUID?
    @State private var hovered = false
    @FocusState private var optionsFocused: Bool
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private func shown(_ space: Space) -> Bool { store.profileVisible && openedOn == space.id }
    @ScreenPref(SidebarToolPreferences.countKey) private var showCount = false

    var body: some View {
        if let space = store.currentSpace {
            row(space.icon ?? "cloud", space, space.name)
            .contextMenu {
                SpaceMenu(store: store, space: space, icons: $icons, theme: $theme, live: $live)
            }
            .popover(isPresented: $icons.presented(when: shown(space))) { SpaceToolsHooks.spaceIcons(store, space) }
            .popover(isPresented: $theme.presented(when: shown(space))) { SpaceToolsHooks.themeEditor(store: store, space: space) }
            .sheet(isPresented: $live.presented(when: shown(space))) {
                LiveFoldersHooks.sheet(store, nil)
            }
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Rename Space") { renameSpace(space, in: store) }
            .accessibilityAction(named: "Change Space Icon") { icons = true }
            .accessibilityAction(named: "Edit Space Appearance") { theme = true }
            .onChange(of: icons || theme || live) { _, open in if open { openedOn = space.id } }
            // What belonged to the Space left behind closes with it.
            .onChange(of: space.id) { icons = false; theme = false; live = false }
        } else if store.isPrivate {
            // A private window is in no Space by design, and the list below it still needs
            // its heading. No click, no rename, no context menu — there is nothing to act on.
            row("eyeglasses", nil, store.profile.name)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Incognito")
            .accessibilityValue(store.profile.name)
            .accessibilityHint("A private window is in no space and keeps nothing.")
        } else {
            // An ordinary window pointing at a Space that is no longer there: deleted from
            // another window, from Settings or from the Library. It has one frame of the
            // profile's name and then falls into a surviving Space — see `resolveStaleSpace`.
            row("cloud", nil, store.profile.name)
            .task { store.resolveStaleSpace() }
            .accessibilityHidden(true)
        }
    }

    private func row(_ icon: String, _ space: Space?, _ name: String) -> some View {
        let highlighted = space.map { hovered || optionsFocused || ((icons || theme) && openedOn == $0.id) } ?? false
        let count = showCount ? SpaceTabCount(store.tabs.lazy.map(\.kind)) : nil
        return HStack(spacing: 0) {
            HStack(spacing: Look.rowSpacing) {
                ZStack {
                    SpaceIcon(icon, filledCloud: true)
                        .font(Look.spaceIcon)
                        .foregroundStyle(Look.inkPrimary)
                        .opacity(highlighted ? 0 : 1)
                    Image(systemName: "chevron.down")
                        .font(Look.spaceIcon.weight(.bold))
                        .foregroundStyle(Look.inkSecondary)
                        .rotationEffect(.degrees(store.pinnedSectionCollapsed ? -90 : 0))
                        .animation(Motion.reduced ? nil : Look.quick, value: store.pinnedSectionCollapsed)
                        .opacity(highlighted ? 1 : 0)
                }
                .animation(reduced ? nil : Look.quick, value: highlighted)
                .id(reduced)
                .frame(width: Look.tileIcon, height: Look.rowHeight)
                .accessibilityHidden(true)
                // Its own identity per Space: a rename in progress ends with its Space,
                // uncommitted, as it did when the whole row was rebuilt.
                SpaceName(store: store, space: space, fallback: name, count: count)
                    .lineLimit(1)
                    .id(space?.id)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(.rect)
            .onTapGesture {
                if space != nil { store.togglePinnedSection() }
            }
            // Match folder rows: rename observes the double click without delaying
            // the single click that folds or unfolds the section.
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                if let space { store.renamingSpace = space.id }
            })
            .vaneKeyboardAction(enabled: space != nil && store.renamingSpace != space?.id) {
                store.togglePinnedSection()
            }
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(space == nil ? [] : .isButton)
            .accessibilityLabel(space == nil ? name : "Space")
            .accessibilityValue(space == nil ? name : "\(name), \(count.map { $0.label + ", " } ?? "")\(store.pinnedSectionCollapsed ? "collapsed" : "expanded")")
            .accessibilityHint(space == nil ? "" : "Click to collapse or expand pinned tabs, double-click to rename this Space.")
            .accessibilityAction {
                if space != nil { store.togglePinnedSection() }
            }

            if let space {
                Menu {
                    SpaceMenu(store: store, space: space, icons: $icons, theme: $theme, live: $live)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(Look.spaceIcon.weight(.bold))
                        .foregroundStyle(Look.inkSecondary)
                        .frame(width: Look.rowTarget, height: Look.rowHeight)
                        .contentShape(.rect)
                }
                .menuStyle(.borderlessButton).tint(Look.inkSecondary)
                .menuIndicator(.hidden)
                .fixedSize()
                .focused($optionsFocused)
                .opacity(hovered || optionsFocused ? 1 : 0)
                .accessibilityHidden(false)
                .accessibilityLabel("Space options")
                .accessibilityValue(space.name)
                .vaneTooltip("Space Options", hint: "Rename, theme, icon, and more", enabled: hovered || optionsFocused)
            }
        }
        .foregroundStyle(Look.inkTertiary)
        .padding(.leading, Look.rowInset)
        .padding(.trailing, space == nil ? Look.rowInset : Look.rowInset / 2)
        .frame(height: Look.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: Look.pillRadius)
                .fill(highlighted ? chromeTheme.hovered : .clear)
                .animation(reduced ? nil : Look.quick, value: highlighted)
                .id(reduced)
        }
        .contentShape(.rect(cornerRadius: Look.pillRadius))
        .onHover { hovered = $0 }
        .padding(.bottom, store.pinnedSectionCollapsed || store.pins.visible.isEmpty
                 ? 0 : Look.sectionGap / 2 - Look.rowGap)
        // Dropping a tab on the space's name pins it — the way into an empty Pinned section
        // now that there is no placeholder slot to drop on.
        .onDrop(of: [.plainText],
                delegate: TabDrop(store: store, target: nil, into: .pinned,
                                  axis: .horizontal, extent: 0, marker: dropMarker, side: .constant(nil)))
        .vaneMotionPolicy()
    }
}

/// Exactly the items Arc offers, minus the ones Vane has nothing behind.
/// ponytail: no Share Space and no Export — those are whole features, not menu items, and an
/// entry that opens an apology is worse than no entry. They belong beside `New Folder` on the
/// day they exist.
/// ponytail: `store` is passed in rather than read from the environment. A context menu is
/// hosted in its own window, and an `@EnvironmentObject` that fails to reach it is a crash,
/// not a blank menu — not a risk worth taking for a shorter initialiser.
private struct SpaceMenu: View {
    let store: TabStore
    let space: Space
    @Binding var icons: Bool
    @Binding var theme: Bool
    /// The one way into a Live Folder when the Pinned section is empty: with no rows there
    /// is no Pinned context menu to right-click.
    @Binding var live: Bool

    /// How many Spaces the profile that owns *this* Space has. The dots this menu hangs off
    /// are the whole strip now, so the Space under the pointer need not be this window's
    /// profile's — and "never its last one" is a question about its own profile, not ours.

    var body: some View {
        Button("Change Space Icon…") { open($icons) }
        Button("Rename Space…") { renameSpace(space, in: store) }
        Button("Edit Space Appearance…") { open($theme) }
        Menu("Set Profile") {
            ForEach(ProfileManager.shared.profiles) { profile in
                Button { Task { @MainActor in await moveSpaceAsync(space, to: profile, from: store) } } label: {
                    if profile.id == space.profileID {
                        Label(profile.name, systemImage: "checkmark")
                    } else {
                        Text(profile.name)
                    }
                }
            }
        }
        Divider()
        Button("New Folder") { spaceMenuTarget(space, from: store)?.newFolder() }
        // Arc asks nothing: signed in, the folder is there on the click. Signed out, the
        // click is the sign-in, and the folder follows it. The sheet is the fallback for a
        // build that cannot do the web flow — see `TabStore.askForLiveFolder`.
        Menu("New Live Folder") {
            Button("GitHub Pull Requests") { newLiveFolder(.pullRequests, in: space) }
            Button("GitHub Issues") { newLiveFolder(.issues, in: space) }
            Divider()
            Button("Feed…") { newLiveFolder(nil, in: space) }
        }
        Divider()
        // Arc's "Manage Spaces…" opens the Library's Spaces view — every Space's pages side
        // by side, draggable between columns — rather than a settings pane.
        Button("Manage Spaces…") { Library.open(.spaces, in: store) }
        Button("Organize Tabs…") { store.organizationSheet = true }
        Button("Save Space as Template…") {
            spaceMenuTarget(space, from: store)?.showWorkspaceTemplates(saving: true)
        }
        Button("Space Templates…") { store.showWorkspaceTemplates() }
        Divider()
        Button("Delete Space") { deleteSpace(space, in: store) }
    }

    /// A GitHub folder (`kind`), or the feed sheet (nil), in the Space this menu hangs off.
    private func newLiveFolder(_ kind: LiveKind?, in space: Space) {
        guard let target = spaceMenuTarget(space, from: store) else { return }
        let sheet = {
            if target === store { open($live) }
            else { DispatchQueue.main.async { target.liveFolderSheet = true } }
        }
        if let kind { target.askForLiveFolder(kind, orShow: sheet) }
        else { target.askForFeedFolder(orShow: sheet) }
    }
}

/// Opens a panel a menu item asked for, one turn of the run loop later.
///
/// A menu item's action runs while the menu is still on its way out, and a popover asked for
/// there is asked for against a view AppKit has not given the pointer back to yet: SwiftUI
/// takes the flag and drops the presentation. The panel then only turns up when something
/// else happens to redraw the row it hangs off — which is why "Edit Space Appearance…" showed
/// nothing until the space's name was pressed again. By the next turn the menu has gone and
/// the popover opens where it was asked for.
@MainActor private func open(_ flag: Binding<Bool>) {
    DispatchQueue.main.async { MainActor.assumeIsolated { flag.wrappedValue = true } }
}

/// Arc renames a Space in the sidebar, not in a dialog: this only arms the field, and
/// `SpaceName` is what commits it.
@MainActor package func renameSpace(_ space: Space, in store: TabStore) {
    guard let window = store.window else { return }
    // The header only edits the Space this window is showing. A dot can belong to another
    // Space or profile, so go there before arming the editor on the store now in the window.
    store.switchTo(space: space)
    guard let showing = TabStore.all.first(where: { $0.window === window }),
          showing.currentSpaceID == space.id else { return }
    showing.renamingSpace = space.id
}

/// Context menus are built around the clicked dot, which can belong to a different Space
/// or profile than the store that drew the menu. Bring that Space into this very window,
/// then return the store that now owns the visible Pinned section.
@MainActor package func spaceMenuTarget(_ space: Space, from store: TabStore) -> TabStore? {
    guard let window = store.window else { return nil }
    store.switchTo(space: space)
    return TabStore.all.first { $0.window === window && $0.currentSpaceID == space.id }
}

/// Asks before deleting. Shared by the sidebar's Space menu and the Manage Spaces card, so
/// both routes show the same warning and the same archive behaviour. The alert and the
/// saves live in VaneSpaceTools (`SpaceActions`).
@MainActor func deleteSpace(_ space: Space, in store: TabStore) {
    SpaceToolsHooks.deleteSpace(space, store)
}

/// The destructive half of Delete Space, separate from the alert so the browser smoke can
/// prove that a parked profile's live navigation is archived before the Space disappears.
@discardableResult
@MainActor package func deleteSpaceConfirmed(_ space: Space, in store: TabStore) -> Bool {
    SpaceToolsHooks.deleteSpaceConfirmed(space, store)
}

/// Set Profile: see `SpaceActions.moveSpace` in VaneSpaceTools.
@MainActor package func moveSpace(_ space: Space, to profile: Profile, from store: TabStore) {
    SpaceToolsHooks.moveSpace(space, profile, store)
}

@MainActor func moveSpaceAsync(_ space: Space, to profile: Profile, from store: TabStore) async {
    await SpaceToolsHooks.moveSpaceAsync(space, profile, store)
}

/// A native footer dot's SwiftUI half (`NativeSpaceDotView`): the dot's context
/// menu, icon and theme popovers and Live Folder sheet, over the dot's slot so each hangs
/// off it as before. Its host takes only the secondary click.
struct NativeSpaceDotShell: View {
    struct Inputs: Equatable {
        var store: TabStore?
        var space: Space?
        var profileVisible = true
        var environment = NativeFooterEnvironment()

        static func == (a: Inputs, b: Inputs) -> Bool {
            a.store === b.store && a.space == b.space && a.profileVisible == b.profileVisible
                && a.environment == b.environment
        }
    }

    let inputs: Inputs
    @ObservedObject var panels: NativeSpaceDotPanels

    var body: some View {
        if let store = inputs.store, let space = inputs.space {
            let id = space.id
            let showIcons = Binding(get: { panels.icons == id }, set: { panels.icons = $0 ? id : nil })
            let showTheme = Binding(get: { panels.theme == id }, set: { panels.theme = $0 ? id : nil })
            let showLive = Binding(get: { panels.live == id }, set: { panels.live = $0 ? id : nil })
            Color.clear
                .contentShape(.rect)
                .contextMenu {
                    SpaceMenu(store: store, space: space, icons: showIcons, theme: showTheme, live: showLive)
                }
                .popover(isPresented: showIcons.presented(when: inputs.profileVisible)) {
                    SpaceToolsHooks.spaceIcons(store, space)
                }
                .popover(isPresented: showTheme.presented(when: inputs.profileVisible)) {
                    SpaceToolsHooks.themeEditor(store: store, space: space)
                }
                // In the Space the window is showing, like "New Folder" beside it in the same menu:
                // a folder belongs to a Pinned section, and this window draws exactly one.
                .sheet(isPresented: showLive.presented(when: inputs.profileVisible)) {
                    LiveFoldersHooks.sheet(store, nil)
                }
                .accessibilityHidden(true)
                .nativeFooterEnvironment(inputs.environment, store: store)
        }
    }
}

enum SpaceDotBlend {
    /// Selection publishes the destination before clearing the preview offset. Both
    /// identities can briefly be equal; a dictionary literal would trap in that frame.
    static func weights(current: UUID, target: UUID, fraction: Double) -> [UUID: Double] {
        let f = min(1, max(0, fraction))
        var weights = [current: 1 - f]
        weights[target, default: 0] += f
        return weights
    }
}

// MARK: - Pinned

/// Only hidden content earns an edge line; elastic scrolling past an end does not.
struct SidebarScrollCutoffs: Equatable {
    var top = false
    var bottom = false

    init() {}

    init(visibleRect: CGRect, contentHeight: CGFloat) {
        top = visibleRect.minY > 0.5
        bottom = visibleRect.maxY < contentHeight - 0.5
    }
}

/// Identifies the sections viewport without assuming it is the first native
/// scroller in a hosted sidebar. This marker owns no input or accessibility node.
@MainActor struct SidebarSectionsViewport: NSViewRepresentable {
    var tracesLiveInput = false
    final class Marker: NSView {
        var tracesLiveInput = false { didSet { refreshTrace() } }
        private var scrollTrace: SidebarScrollTrace?
        private weak var tracedClip: NSClipView?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            refreshTrace()
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            refreshTrace()
        }
        func refreshTrace() {
            guard SidebarScrollTrace.enabled else { return }
            let clip = tracesLiveInput && window != nil ? enclosingScrollView?.contentView : nil
            guard clip !== tracedClip else { return }
            stopTrace()
            tracedClip = clip
            if let clip { scrollTrace = SidebarScrollTrace(clip: clip, marker: self) }
        }
        func stopTrace() {
            scrollTrace?.detach()
            scrollTrace = nil
            tracedClip = nil
        }
        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(false)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker(frame: .zero) }
    func updateNSView(_ view: Marker, context: Context) {
        view.tracesLiveInput = tracesLiveInput
        if SidebarScrollTrace.enabled {
            DispatchQueue.main.async { [weak view] in view?.refreshTrace() }
        }
    }
    static func dismantleNSView(_ view: Marker, coordinator: ()) {
        view.tracesLiveInput = false
        view.stopTrace()
    }

    /// Called only when a prepared sidebar is claimed, never during finger tracking.
    static func scrollView(in root: NSView) -> NSScrollView? {
        var markers: [Marker] = []
        func visit(_ view: NSView) {
            guard markers.count < 2 else { return }
            if let marker = view as? Marker { markers.append(marker) }
            for child in view.subviews { visit(child) }
        }
        visit(root)
        guard markers.count == 1, let scroll = markers[0].enclosingScrollView,
              scroll.isDescendant(of: root) else { return nil }
        return scroll
    }
}

/// Short content still fills the scroll viewport. Only this frame observes the
/// viewport's height: as state of the layout it rebuilt the header and every
/// section on each frame of a vertical window resize.
final class SidebarViewportHeight: ObservableObject {
    @Published var height: CGFloat = 0
    /// While the pointer is over the sidebar, content keeps the tallest height it has had.
    /// Scrolled to the bottom, a closed tab would otherwise shrink it, the offset would
    /// clamp, and every row above would jump down instead of the rows below moving up
    /// (the next close button would no longer sit under the pointer). Chrome holds tab
    /// widths the same way; leaving the sidebar lets the slack go.
    @Published var held: CGFloat = 0
    var natural: CGFloat = 0
    var hovering = false

    func measure(_ height: CGFloat) {
        natural = height
        if hovering, height > held { held = height }
    }

    func hover(_ inside: Bool) {
        hovering = inside
        let next = inside ? natural : 0
        if held != next { held = next }
    }
}

private struct SidebarViewportMinimumHeight: ViewModifier {
    @ObservedObject var viewport: SidebarViewportHeight

    func body(content: Content) -> some View {
        content.frame(minHeight: max(viewport.height, viewport.held), alignment: .top)
    }
}

/// The settled sidebar and its swipe preview share the fixed heading and scroll viewport.
package struct SpaceSectionsLayout<Header: View, Rows: View>: View {
    var initialOffset: CGFloat = 0
    var resetIdentity: UUID?
    var animatesCutoffs = true
    var retainsRows = false
    var tracesLiveInput = false
    var allowsWindowDrag = true
    var reportOffset: (CGFloat) -> Void = { _ in }
    @ViewBuilder let header: () -> Header
    @ViewBuilder let rows: () -> Rows
    // Native row owners already provide the section's complete fixed extent.
    // Measure the few surrounding siblings eagerly instead of estimating them.
    @Environment(\.nativeCachedSidebarBatches) private var cachesNativeGroupedSectionRows
    /// Held, not observed: only `SidebarViewportMinimumHeight` follows it.
    @State private var viewport = SidebarViewportHeight()
    @State private var cutoffs = SidebarScrollCutoffs()
    @State private var measuredCutoffs = false
    @Environment(\.displayScale) private var displayScale

    /// The memberwise initializer, spelled out so VaneWindows' welcome preview can lay one out.
    package init(initialOffset: CGFloat = 0, resetIdentity: UUID? = nil, animatesCutoffs: Bool = true,
                 retainsRows: Bool = false, tracesLiveInput: Bool = false, allowsWindowDrag: Bool = true,
                 reportOffset: @escaping (CGFloat) -> Void = { _ in },
                 @ViewBuilder header: @escaping () -> Header, @ViewBuilder rows: @escaping () -> Rows) {
        self.initialOffset = initialOffset; self.resetIdentity = resetIdentity
        self.animatesCutoffs = animatesCutoffs; self.retainsRows = retainsRows
        self.tracesLiveInput = tracesLiveInput; self.allowsWindowDrag = allowsWindowDrag
        self.reportOffset = reportOffset; self.header = header; self.rows = rows
    }

    package var body: some View {
        VStack(spacing: Look.rowGap) {
            header()
            // A barrier: a section's height change re-lays the scroll content only, never the
            // header and the window above it. Its proposal is the space left, as before.
            GeometryReader { _ in scroller }
        }
    }

    private var scroller: some View {
            ScrollView {
                rowStack
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport.measure($0) }
                    .modifier(SidebarViewportMinimumHeight(viewport: viewport))
                    .background {
                        if allowsWindowDrag { WindowDragArea() }
                    }
                    .background(SidebarSectionsViewport(tracesLiveInput: tracesLiveInput))
            }
            .scrollIndicators(.never)
            // A list change lands at once; the native sections play its motion on layers.
            .nativeSidebarFlipMotion()
            .modifier(ScrollViewportPosition(initialOffset: initialOffset, resetIdentity: resetIdentity,
                offersScrollToTop: true, animatesScrollToTop: animatesCutoffs))
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y } action: { _, offset in
                reportOffset(offset)
            }
            .onScrollGeometryChange(for: SidebarScrollCutoffs.self) {
                SidebarScrollCutoffs(visibleRect: $0.visibleRect, contentHeight: $0.contentSize.height)
            } action: { _, value in
                // A newly mounted swipe ghost must already match the settled viewport.
                var transaction = Transaction()
                transaction.disablesAnimations = !measuredCutoffs
                withTransaction(transaction) {
                    cutoffs = value
                    measuredCutoffs = true
                }
            }
            .overlay(alignment: .top) { cutoffLine(visible: cutoffs.top) }
            .overlay(alignment: .bottom) { cutoffLine(visible: cutoffs.bottom) }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport.height = $0 }
            .onHover { viewport.hover($0) }
            .onChange(of: resetIdentity) { viewport.held = 0 }
    }

    @ViewBuilder private var rowStack: some View {
        if retainsRows || cachesNativeGroupedSectionRows || NativeCachedSidebarBatchesExperiment.enabled {
            VStack(spacing: Look.rowGap) { rows() }
        } else {
            LazyVStack(spacing: Look.rowGap) { rows() }
        }
    }

    private func cutoffLine(visible: Bool) -> some View {
        Rectangle().fill(Look.hairline)
            .frame(height: 1 / max(1, displayScale))
            .opacity(visible ? 1 : 0)
            .animation(animatesCutoffs ? Look.quick : nil, value: visible)
            .vaneMotionPolicy()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// The live content mounted for both ordinary Space switches and profile handoffs.
struct SidebarSpaceContent: View {
    @EnvironmentObject var store: TabStore

    var body: some View { SidebarSpacePresentation(store: store) }
}

private struct SidebarSpacePresentation: View {
    @SidebarMembershipObserved var store: TabStore
    /// The complete-strip boundary preserves this namespace. Grouped native row
    /// roots must also pass cross-root row/tile morph parity before production.
    @Namespace private var strip

    var body: some View {
        SpaceSidebarStrip(store: store, favorites: Favorites(store: store),
                          sections: SidebarSpaceSectionContent(store: store))
            .environment(\.strip, strip)
    }
}

private struct SidebarSpaceSectionContent: View {
    /// Deaf to folding: Pinned's rows resolve and redraw in `PinnedTabs`. Whether there are
    /// any, all this reads of them, is the same open or folded.
    @SidebarMembershipObserved var store: TabStore
    @State private var pinnedRowsCache = Feel02SidebarRowsCache()
    /// Held, not observed: the Tidy divider kept while it fades out. See `SidebarTidyExit`.
    @State private var tidyExit = SidebarTidyExit()
    /// Renders again once that fade is over, to let the divider go.
    @State private var tidyExitPass = 0
    @Environment(\.nativeCachedSidebarBatches) private var groupedNativeRows

    var body: some View {
        let _ = tidyExitPass
        let pinned = pinnedRowsCache.resolve(in: store, shape: store.pins)
        SpaceSectionsLayout(resetIdentity: store.currentSpaceID,
                            retainsRows: Feel02SidebarRowsCache.retainsRows(in: store),
                            tracesLiveInput: true,
                            reportOffset: { store.spaceGesture.sidebarOffset = $0 }) {
            SpaceRow(store: store).sittingOutSpaceSwitch(store.currentSpaceID)
        } rows: {
            let tidy = TidyTabs.todayCount(store) > 0
            let leaving = tidyExit.leaving(shown: tidy, in: store.currentSpaceID)
            PinnedTabs(store: store)
            Group {
                if tidy || leaving {
                    TidyRow().sittingOutSpaceSwitch(store.currentSpaceID)
                        // A list change lands at once (see `nativeSidebarFlipMotion`) and the
                        // rows below move on layers; the divider itself still fades on the
                        // list's own curve. Only its opacity: where it lies is the stack's.
                        .opacity(leaving ? 0 : 1)
                        // Only as it starts or stops leaving: any wider, and SwiftUI would
                        // move it too, on top of the layers carrying it.
                        .transaction(value: leaving) { transaction in
                            if let flip = transaction.nativeSidebarFlip { transaction.animation = flip.animation }
                        }
                        // Leaving, it takes no room and fades where it was, as a removal
                        // transition did, while the rows below slide up over it.
                        .frame(height: leaving ? 0 : nil, alignment: .top)
                        .padding(.bottom, leaving ? -Look.rowGap : 0)
                        .allowsHitTesting(!leaving)
                        .accessibilityHidden(leaving)
                        .transition(.opacity)
                }
            }
            // Arriving, it fades in as an insertion on the same curve. (Back before it has
            // gone, it is still in place and only its opacity returns.)
            .transaction(value: tidy) { [arriving = tidyExit.arriving] transaction in
                if arriving, let flip = transaction.nativeSidebarFlip { transaction.animation = flip.animation }
            }
            .onChange(of: leaving) { _, leaving in
                guard leaving else { return }
                // Gone once the fade has played; it is invisible from then on either way.
                let generation = tidyExit.generation
                DispatchQueue.main.asyncAfter(deadline: .now() + NativeSidebarFlip(approximating: Look.list).duration) {
                    if tidyExit.finish(generation) { tidyExitPass &+= 1 }
                }
            }
            NewTabRow(store: store)
                // Everything from here down slides by the divider's pitch as it comes or goes.
                .background(NativeSidebarFlipInsertion(present: tidy, extent: Look.tidyPitch))
                .sittingOutSpaceSwitch(store.currentSpaceID)
                .background(alignment: .topLeading) {
                    // An empty native owner still acknowledges its section, but
                    // must not become an extra child in the spaced row stack.
                    if pinned.rows.isEmpty && (groupedNativeRows || NativeCachedSidebarBatchesExperiment.enabled) {
                        SidebarSectionRows(store: store, snapshot: pinned, readinessSection: "pinned",
                                           pullRequests: [], transition: .rowCollapse) { _, _, _ in EmptyView() }
                            .frame(height: 0)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            OpenTabs(store: store)
            TodayEndDropArea(store: store).sittingOutSpaceSwitch(store.currentSpaceID)
        }
    }
}

extension View {
    /// The header, divider and New Tab row stay the same views from Space to Space, and land
    /// on the new Space without animating. Rebuilt per Space (an `id`), they cost about 20 ms
    /// of every switch's first frame: the header's menu, popovers and controls made anew.
    func sittingOutSpaceSwitch(_ space: UUID?) -> some View {
        transaction(value: space) { transaction in
            transaction.animation = nil
            transaction.disablesAnimations = true
            transaction.nativeSidebarFlip = nil
        }
    }
}

/// Keeps the Tidy divider in the stack after Today empties, until its fade has played: a
/// list change lands at once, so a removal transition would have nothing to animate it with.
@MainActor final class SidebarTidyExit {
    private var shown = false
    private var space: UUID?
    private var exiting = false
    private(set) var generation = 0
    /// Whether the last render inserted the divider, rather than kept one still fading out.
    private(set) var arriving = false

    /// Whether the divider is on its way out. Changes state only when its inputs do, so the
    /// stack may evaluate its rows any number of times for one change.
    func leaving(shown now: Bool, in space: UUID?) -> Bool {
        guard now != shown || space != self.space else { return exiting }
        defer { shown = now; self.space = space }
        arriving = now && !shown && (!exiting || space != self.space)
        if now || space != self.space { exiting = false; generation &+= 1; return false }
        if shown { exiting = true; generation &+= 1 }
        return exiting
    }

    /// The fade begun at `generation` is over; true when that lets the divider go.
    func finish(_ generation: Int) -> Bool {
        guard generation == self.generation, exiting else { return false }
        exiting = false
        return true
    }
}

/// Arc's Pinned section: the tabs that stay, drawn as ordinary rows between the space's name
/// and the New Tab divider. Deliberately the same row as a Today tab — in Arc the two are
/// indistinguishable to look at, and the divider below is the only thing that says which is
/// which. What differs is behaviour: a pinned tab never auto-archives, and ⌘W leaves it
/// exactly where it is.
private struct PinnedTabs: View {
    @SidebarObserved var store: TabStore
    @State private var rowsCache = Feel02SidebarRowsCache()

    /// One observer of `LiveFolders` for the whole section, rather than one per row: the
    /// glyphs all come out of the same object, and a hundred pinned rows each watching it
    /// is a hundred redraws for one refresh.
    var body: some View {
        PinnedSection(store: store, live: LiveFoldersState.shared(for: store.profileID),
                      snapshot: rowsCache.resolve(in: store, shape: store.pins))
    }
}

private struct PinnedSection: View {
    /// Folding reaches it as a new `snapshot`.
    @SidebarMembershipObserved var store: TabStore
    @ObservedObject var live: LiveFoldersState
    let snapshot: Feel02SidebarRowsCache.Snapshot
    @State private var sheet = false

    var body: some View {
        // Drawn from `store.pins`, not from the strip: a folder is not a tab, and the order
        // the rows are in is the folders’, which is what `Pins` is for. Only the entries that
        // actually draw a row are counted — a pinned pane that is not its split's lead, and
        // an entry whose tab has gone, draw nothing. See `OpenTabs`.
        let available = snapshot.rows
        // Empty is nothing, as in Arc: the divider follows the space’s name, and this
        // section draws no row at all — not even an empty one while a drag is in flight,
        // which would push the whole strip down a pitch under the pointer and take
        // `Landing`'s arithmetic with it. The way in is the divider below, which is the end
        // of this list and takes a drop as one; the space row above; ⌘⇧D; or New Folder.
        Group {
            if !available.isEmpty {
                SidebarSectionRows(store: store, snapshot: snapshot, readinessSection: "pinned", collapsed: store.pinnedSectionCollapsed,
                                   pullRequests: pullRequests(of: available), transition: .rowCollapse) { row, _, _ in
                    ShapeRow(store: store, row: row.visible, tab: row.tab,
                             shape: \.pins, pr: presentation(of: row.visible))
                }
                .padding(.bottom, store.pinnedSectionCollapsed ? -Look.rowGap : 0)
                .contextMenu {
                    Button("New Folder") { store.newFolder() }
                    Menu("New Live Folder") {
                        Button("GitHub Pull Requests") { store.askForLiveFolder(.pullRequests) { open($sheet) } }
                        Button("GitHub Issues") { store.askForLiveFolder(.issues) { open($sheet) } }
                        Divider()
                        Button("Feed…") { store.askForFeedFolder { open($sheet) } }
                    }
                }
                .sheet(isPresented: $sheet.presented(when: store.profileVisible)) {
                    LiveFoldersHooks.sheet(store, nil)
                }
                .accessibilityHidden(store.pinnedSectionCollapsed)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Pinned Tabs")
                .accessibilityValue("\(store.pins.tabs.count) pinned")
            }
        }
        .onChange(of: store.currentSpaceID) { sheet = false }
    }

    /// Every mark the rows below will be handed, which is all their builder reads that a
    /// row does not observe for itself. Nothing to work out without a live folder.
    private func pullRequests(of rows: [SidebarRows.Row]) -> [GitHub.Row?] {
        guard store.pins.entries.contains(where: { $0.folder?.live != nil }) else { return [] }
        return rows.map { presentation(of: $0.visible) }
    }

    /// The pull request a row stands for — only for a row a live folder actually owns, so a
    /// page dragged into one, and every row elsewhere in the sidebar that happens to be on
    /// the same page, wears no mark.
    private func presentation(of row: Pins.Visible) -> GitHub.Row? {
        guard let id = row.entry.tab, let folder = store.pins.folder(holding: id),
              folder.live != nil, let url = store.rowURL(id) else { return nil }
        return live.row(of: url, in: folder)
    }
}

/// One line of a section that has folders — a folder or one of the tabs in it — stepped in
/// by how deep it sits. The indent is the only thing that says a tab is inside a folder,
/// which is exactly how Arc says it. Pinned draws these and so does Today; `shape` is which
/// of the two, and the only thing that differs between them.
private struct ShapeRow: View {
    /// Not `@SidebarObserved`: the row reads only the splits. See `TabRow`.
    @SliceObserved<SidebarRowSlice> var store: TabStore
    let row: Pins.Visible
    let tab: Tab?
    let shape: ReferenceWritableKeyPath<TabStore, Pins>
    /// The pull request this row stands for, when a live folder owns it. Through the
    /// environment rather than through `StripRow` and `TabRow`'s signatures: only the Pinned
    /// section can know it, the row's label and icon draw it, and every other row in
    /// the app — Today, a pane strip, the Library — correctly gets the default of nil.
    var pr: GitHub.Row?

    var body: some View {
        // A concrete container gives LazyVStack one child per resolved row. Group
        // exposes the conditional subtree, making scrolling resolve its view list again.
        HStack(spacing: 0) {
            if let folder = row.entry.folder {
                FolderRow(store: store, folder: folder, shape: shape)
            } else if let tab {
                let folded = shape == \TabStore.todayShape ? row.entry.folded : nil
                // StripRow, not TabRow: a tab that is a pane of a split is drawn as the
                // split's one row, at its lead pane's place. Which split, if any, is worked
                // out here: this view hears every outline publication, and the row's drop
                // target and overlays are rebuilt only when the answer changes.
                let split = store.split(containing: tab.id)
                StripRow(store: store, tab: tab, split: split,
                         lead: split.map { store.leadPane($0) == tab.id } ?? false)
                    .environment(\.hasBranchDisclosure, folded != nil)
                    .environment(\.hiddenBranchTabs, row.entry.hiddenTabCount)
                    // Keep the disclosure above the row's selection and drag gestures.
                    .overlay(alignment: .leading) {
                        if let folded {
                            BranchDisclosure(store: store, root: tab.id, folded: folded,
                                             hiddenTabCount: row.entry.hiddenTabCount)
                        }
                    }
            }
        }
        .padding(.leading, CGFloat(row.depth) * Look.folderIndent)
        .modifier(TidyRowFeedback(feedback: store.feedback, id: row.id))
        .environment(\.livePR, pr)
    }
}

/// Which part of a folder row a drop is over: its edges reorder, its middle puts the thing
/// inside. A tab row has the same three (`Landing.Band`): its middle is the tab itself.
private enum FolderZone: Equatable { case before, inside, after }

/// A folder in the Pinned section: its glyph, its name and a chevron that says whether it is
/// folded. Clicking anywhere on it folds or unfolds; everything else it can be is in its
/// right-click menu, which is the only route the keyboard and VoiceOver have.
private struct FolderRow: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.sidebarDropMarker) private var dropMarker
    /// Its own folding arrives as a new `folder`.
    @SidebarMembershipObserved var store: TabStore
    let folder: Folder
    /// Which section's shape this folder is in — `\.pins` or `\.todayShape`.
    let shape: ReferenceWritableKeyPath<TabStore, Pins>
    @State private var dragWidth = Look.sidebarWidth - Look.inset * 2
    @Environment(\.colorScheme) private var colorScheme
    @State private var zone: FolderZone?
    @State private var icons = false
    @State private var editing = false
    // Slower than the library's 250 ms: a pass over a closed folder shouldn't pop its search.
    @StateObject private var hover = DownloadsHover(openDelay: 600)

    @ObservedObject private var dragging = Dragging.shared
    private var locked: Bool { store.isFolderLocked(folder.id) }
    /// Arc's hover list: only on a closed, unlocked folder that holds tabs, and never mid-drag
    /// or mid-rename.
    private var hoverTabs: [Tab] {
        guard isEnabled, folder.collapsed, !locked, !dragging.active, store.renamingFolder != folder.id
        else { return [] }
        let ids = Set(store[keyPath: shape].tabs(in: folder.id))
        return store.accessibleTabs.filter { ids.contains($0.id.uuidString) }   // drops locked subfolders' tabs
    }
    private var receiving: Bool { isEnabled && dragging.active && zone == .inside }
    /// An extension's status, for VoiceOver: the sidebar shows it only on the icon.
    static func status(_ folder: Folder) -> String {
        switch folder.extensionStatus {
        case .working: ", working"
        case .attention: ", needs you"
        case .done: ", done"
        case nil: ""
        }
    }
    private var showsArrivals: Bool {
        !locked && folder.collapsed && folder.live != nil
            && store[keyPath: shape].entries.contains {
                $0.parent == folder.id && $0.tab != nil && $0.liveArrival == true
            }
    }

    var body: some View {
        dropRow
        .simultaneousGesture(TapGesture(count: 2).onEnded { store.renamingFolder = folder.id })
        .contextMenu {
            FolderMenu(store: store, folder: folder, shape: shape,
                       icons: $icons, editing: $editing)
        }
        .popover(isPresented: $icons.presented(when: store.profileVisible)) {
            FolderIcons(store: store, folder: folder, shape: shape)
                .environment(\.nativeSidebarNavigationRow, nil)
                .environment(\.bufferedSidebarFocus, nil)
        }
        .sheet(isPresented: $editing.presented(when: store.profileVisible)) {
            LiveFoldersHooks.sheet(store, folder)
                .environment(\.nativeSidebarNavigationRow, nil)
                .environment(\.bufferedSidebarFocus, nil)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(folder.shownName + Self.status(folder))
        .accessibilityValue(state)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(locked ? "Unlocks with Touch ID or your Mac password." : "Activate to expand or collapse this folder.")
        .accessibilityAction { store.toggleFolder(folder.id, in: shape) }
        .accessibilityAction(named: locked ? "Unlock Folder" : "Lock Folder") {
            if locked { store.toggleFolder(folder.id, in: shape) } else { store.lockFolder(folder.id) }
        }
        .accessibilityAction(named: "Rename Folder") { store.renamingFolder = folder.id }
        .accessibilityAction(named: "Change Icon") { icons = true }
        .accessibilityAction(named: "Archive All Tabs in Folder") {
            store.archiveFolder(folder.id, in: shape)
        }
        .accessibilityAction(named: "Dissolve Folder") { store.deleteFolder(folder.id, in: shape) }
        // The live commands reach the keyboard and VoiceOver the same way every other folder
        // command does — and only on a live folder, as in the menu above.
        .modifier(LiveFolderActions(store: store, folder: folder, editing: $editing))
        // "Live Folder Created", hanging off the folder the click just made. Also out of the
        // chain above, and for the same reason.
        .modifier(LiveFolderCallout(store: store, folder: folder))
        .nativeSidebarPresented(icons || editing)
    }

    private var dropRow: some View {
        labelRow()
        // A drop *into* the folder fills the whole row; a drop beside it draws a line at the
        // edge it will land on. Behind `SidebarRow`, whose own fill is clear at rest.
        .background(receiving ? chromeTheme.selected : .clear,
                    in: .rect(cornerRadius: Look.pillRadius))
        .overlay {
            RoundedRectangle(cornerRadius: Look.pillRadius)
                .strokeBorder(.tint.opacity(receiving ? 0.6 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(Motion.reduced ? nil : Look.quick, value: receiving)
        .overlay(alignment: zone == .after ? .bottom : .top) {
            DropLine(on: zone == .before || zone == .after, axis: .vertical, target: folder.id.uuidString)
                .offset(y: zone == .after ? Look.rowGap / 2 : -Look.rowGap / 2)
        }
        .vaneTooltip(folder.shownName, hint: locked ? "Unlock with Touch ID or your Mac password" : "Click to expand or collapse")
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { dragWidth = $0 }
        .onDrag { folderDragPayload(folder) } preview: {
            labelRow(held: true)
                .frame(width: dragWidth)
                .environmentObject(store)
                .environment(\.colorScheme, colorScheme)
        }
        .padding(.vertical, Look.rowGap / 2)
        .onDrop(of: [.plainText],
                delegate: FolderDrop(store: store, folder: folder, shape: shape, marker: dropMarker, zone: $zone))
        .padding(.vertical, -Look.rowGap / 2)
        .onHover { hover.setHovered($0, over: .button) }
        .background {
            let tabs = hover.isVisible ? hoverTabs : []
            FavouritePreviewPanel(visible: hover.isVisible && !tabs.isEmpty, keyboard: false,
                content: AnyView(FolderHoverList(store: store, folder: folder, tabs: tabs, close: { hover.dismiss() },
                                                 holding: {
                    // A fading or torn-down list can still report "held"; only a showing panel may hold.
                    if !$0 || hover.isVisible { hover.setHovered($0, over: .preview) }
                })
                    .spaceChrome(store)),
                dismiss: { hover.dismiss() })
        }
        .onChange(of: folder.collapsed) { _, _ in hover.dismiss() }
        // Locked, renamed, dragged or emptied while showing: the panel hides without a hover-out,
        // so clear the hold too or it reopens later on its own.
        .onChange(of: hover.isVisible && hoverTabs.isEmpty) { _, gone in if gone { hover.dismiss() } }
        .onChange(of: isEnabled) { _, enabled in if !enabled { zone = nil } }
        .onChange(of: dragging.active) { _, active in if !active { zone = nil } }
    }

    private func labelRow(held: Bool = false) -> some View {
        SidebarRow(selected: false, held: held,
                   keyboardEnabled: store.renamingFolder != folder.id, action: { store.toggleFolder(folder.id, in: shape) }) {
            // A drag preview is drawn to an image, which native decorations can't be.
            FolderGlyph(folder: folder, live: LiveFoldersState.shared(for: store.profileID), dropOpen: receiving,
                        allowsHoverPreview: !held && !locked, showsArrivals: showsArrivals, native: !held)
        } label: {
            if !held && store.renamingFolder == folder.id {
                FolderNameField(store: store, folder: folder, shape: shape)
            } else {
                Text(folder.shownName).font(Look.folderTitle)
            }
        } trailing: {
            FolderDisclosure(folder: folder, locked: locked, native: !held)
        }
    }

    /// Out of the chain because the chain is already at the type-checker's ceiling, and one
    /// more concatenation in it stops the file compiling.
    private var state: String {
        let failed = folder.live != nil
            && LiveFoldersState.shared(for: store.profileID).failing.contains(folder.id)
        return (folder.live == nil ? "Folder, " : "Live folder, ")
            + "\(store[keyPath: shape].tabs(in: folder.id).count) tabs, "
            + (locked ? "locked" : (folder.collapsed ? "collapsed" : "expanded"))
            + (showsArrivals ? ", new pull requests shown below" : "")
            + (failed ? ", last refresh failed" : "")
    }
}

struct FolderDisclosure: View {
    let folder: Folder
    let locked: Bool
    /// The chevron turns on its own layer; see `NativeSidebarDecoration`.
    var native = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    var body: some View {
        HStack(spacing: 6) {
            if let status = folder.extensionStatus {
                ExtensionFolderStatus(status: status, reduced: reduced).font(Look.rowGlyph.weight(.bold))
            }
            if folder.requiresAuthentication == true {
                Image(systemName: locked ? "lock.fill" : "lock.open.fill")
                    .font(Look.rowGlyph)
                    .contentTransition(.symbolEffect(.replace))
                    .transaction { if Motion.reduced { $0.disablesAnimations = true } }
            }
            if !locked, native {
                let degrees: Double = folder.collapsed ? -90 : 0
                let chevron = Image(systemName: "chevron.down").font(Look.rowGlyph)
                // The chevron's own layout box, which the decoration fills.
                chevron.hidden().overlay {
                    NativeSidebarDecoration(.turn(degrees: degrees), reduced: reduced) {
                        chevron.rotationEffect(.degrees(degrees))
                    }
                }
            } else if !locked {
                Image(systemName: "chevron.down")
                    .font(Look.rowGlyph)
                    .rotationEffect(.degrees(folder.collapsed ? -90 : 0))
                    .animation(reduced ? nil : Look.quick, value: folder.collapsed)
                    // Replace only the decoration to stop an in-flight rotation when
                    // policy changes; the folder row/editor keep their identity.
                    .id(reduced)
            }
        }
        .vaneMotionPolicy()
        .foregroundStyle(Look.inkSecondary)
        .accessibilityHidden(true)
    }
}

/// A folder’s glyph in a favicon’s box, so its name lines up with the tab titles around it.
/// An emoji is text and an SF Symbol is an image; `Folder.iconIsEmoji` is what tells them
/// apart, and it does so by looking at the string rather than by a second stored field.
/// The icon of the extension that made a folder, once that extension has loaded.
private struct ExtensionFolderBadge: View {
    let owner: String
    @ObservedObject private var host = ExtensionHost.shared

    var body: some View {
        if let image = host.icon(owner: owner) {
            Image(nsImage: image).resizable().interpolation(.high)
                .frame(width: Look.sourceBadge, height: Look.sourceBadge).accessibilityHidden(true)
        }
    }
}

/// An extension's status at the end of its folder's row, as Claude reports it: a spinner
/// while it works, a bell when it needs you, a check when it is done.
private struct ExtensionFolderStatus: View {
    let status: Folder.ExtensionStatus
    let reduced: Bool

    var body: some View {
        switch status {
        case .working:
            ProgressView().controlSize(.small).scaleEffect(0.8).frame(width: 14, height: 14)
        case .attention:
            Image(systemName: "bell.fill").foregroundStyle(Look.warning)
                .symbolEffect(.wiggle, options: .repeat(.continuous), isActive: !reduced)
        case .done:
            Image(systemName: "checkmark").foregroundStyle(Color.green)
        }
    }
}

struct FolderGlyph: View {
    let folder: Folder
    @Environment(\.rowHovering) private var hovering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    /// nil where the badge would be noise rather than news — the drag preview.
    var live: LiveFoldersState? = nil
    var dropOpen = false
    var allowsHoverPreview = true
    var showsArrivals = false
    /// The default icon opens on its own layer; see `NativeSidebarDecoration`.
    var native = false
    private var arrivalMark: Bool { showsArrivals && folder.collapsed && !dropOpen }
    /// Arc's folder artwork, whose front panel a source badge is projected onto. Mac
    /// style's Finder symbol has no panel, so its badges sit in the corner as on a custom icon.
    private var faceArtwork: Bool { folder.icon == Folder.defaultIcon && !Look.mac }
    private var reduced: Bool { reduceMotion || batterySaver.isActive }
    private var expanded: Bool { !folder.collapsed || dropOpen }
    private var previewing: Bool { allowsHoverPreview && hovering && !reduced }
    private var iconOpen: Bool { expanded || previewing }
    private var openness: CGFloat { iconOpen ? 1 : 0 }
    var body: some View {
        Group {
            if folder.icon == Folder.defaultIcon, Look.mac {
                MacFolderIcon()
                    .frame(width: Look.tileIcon, height: Look.tileIcon)
            } else if folder.icon == Folder.defaultIcon, native {
                // The colour `FolderIcon` fills with, through the outline its layer draws.
                NativeSidebarDecoration(.folder(open: iconOpen), reduced: reduced) {
                    // Wider than the box: the open outline leans out past it.
                    Rectangle().fill(.foreground).frame(width: Look.tileIcon * 2, height: Look.tileIcon * 2)
                }
                .frame(width: Look.tileIcon, height: Look.tileIcon)
            } else if folder.icon == Folder.defaultIcon {
                FolderIcon(open: expanded, previewing: previewing)
                    .frame(width: Look.tileIcon, height: Look.tileIcon)
                    .id(reduceMotion || batterySaver.isActive)
            } else if folder.iconIsEmoji {
                Text(folder.icon).font(Look.small)
            } else {
                Image(systemName: folder.icon)
            }
        }
        .frame(width: Look.tileIcon)
        .overlay {
            Image(systemName: "ellipsis")
                .font(.system(size: 9, weight: .bold))
                .offset(y: 1.5)
                .opacity(arrivalMark && (!faceArtwork || live == nil) ? 1 : 0)
                .animation(reduced ? nil : Look.quick, value: arrivalMark)
                .transaction { if reduced { $0.disablesAnimations = true } }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Source artwork belongs to the front panel and follows its exact shear.
        // Arrival dots replace it on collapsed default folders; custom icons keep
        // their corner badge because their artwork has no folder face to project.
        .overlay(alignment: .bottomTrailing) {
            if folder.live != nil, let live {
                if faceArtwork {
                    LiveBadge(live: live, folder: folder.id, feed: folder.live?.feedURL,
                              showsArrivals: arrivalMark)
                        .offset(FolderFace.badgeOffset)
                        .frame(width: Look.tileIcon, height: Look.tileIcon)
                        .modifier(FolderFaceProjection(openness: openness))
                        .id(reduced)
                        .animation(reduced ? nil : FolderMotion.animation(opening: iconOpen), value: iconOpen)
                        // The arrival dots and the GitHub mark swap with a small spring, not a cut.
                        .animation(reduced ? nil : .spring(duration: UIAnimation.feedback.duration(0.35),
                                                           bounce: 0.3), value: arrivalMark)
                } else {
                    LiveBadge(live: live, folder: folder.id, feed: folder.live?.feedURL)
                        .offset(x: Look.sourceBadgeOffset, y: Look.sourceBadgeOffset)
                }
            } else if let owner = folder.extensionOwner {
                // An extension's folder wears its icon, as a live folder wears GitHub's.
                let badge = ExtensionFolderBadge(owner: owner)
                if faceArtwork {
                    badge.opacity(arrivalMark ? 0 : 1)
                        .offset(FolderFace.badgeOffset)
                        .frame(width: Look.tileIcon, height: Look.tileIcon)
                        .modifier(FolderFaceProjection(openness: openness))
                        .id(reduced)
                        .animation(reduced ? nil : FolderMotion.animation(opening: iconOpen), value: iconOpen)
                } else {
                    badge.offset(x: Look.sourceBadgeOffset, y: Look.sourceBadgeOffset)
                }
            }
        }
        .animation(reduced ? nil : FolderMotion.animation(opening: iconOpen), value: arrivalMark)
        .transaction { if reduced { $0.disablesAnimations = true } }
    }
}

/// Right-clicking a folder, in Arc’s order: what it is called, whether it is open, and the
/// two ways to be rid of it. Deleting keeps the tabs; archiving keeps the folder.
private struct FolderMenu: View {
    let store: TabStore
    let folder: Folder
    let shape: ReferenceWritableKeyPath<TabStore, Pins>
    @Binding var icons: Bool
    @Binding var editing: Bool

    var body: some View {
        Button("Rename…") { store.renamingFolder = folder.id }
        Button("Change Icon…") { icons = true }
        Button(store.isFolderLocked(folder.id) ? "Unlock Folder…" : (folder.collapsed ? "Unfold" : "Collapse")) {
            store.toggleFolder(folder.id, in: shape)
        }
        if !store.isFolderLocked(folder.id) {
            Button("Lock Folder") { store.lockFolder(folder.id) }
        }
        if folder.requiresAuthentication == true {
            Button("Remove Lock…") { store.removeFolderLock(folder.id) }
        }
        // Only on a folder that has something to refresh: an ordinary folder is filled by
        // hand and there is nothing for these to do.
        if folder.live != nil {
            Divider()
            Button("Refresh Now") {
                LiveFoldersHooks.refreshNow(store.profileID, folder.id)
            }
            Button("Edit Live Folder…") { open($editing) }
                .disabled(store.isFolderLocked(folder.id))
            // Nothing is closed: the folder keeps exactly the rows it has and simply stops
            // being told what to hold.
            Button("Stop Keeping Filled") {
                LiveFoldersHooks.stopKeepingFilled(store.profileID, folder.id, true)
            }
        }
        Divider()
        // ponytail: not in Today, where a folder with nothing in it is removed the moment it
        // is made — see `Pins.removeEmptyFolders`. A menu item that leaves nothing behind is
        // worse than one that is not there.
        if shape == \TabStore.pins {
            Button("New Folder") { store.newFolder(beside: folder.id, in: shape) }
        }
        // An extension's folders: whether its groups share one folder (`gather`).
        if shape == \TabStore.todayShape, let owner = folder.extensionOwner {
            let name = ExtensionHost.host(for: store.profileID).loaded
                .first { $0.context.baseURL.host == owner }?.context.webExtension.displayName ?? folder.name
            Toggle("Keep \(name) Groups in One Folder", isOn: Binding(
                get: { ExtensionTabGroups.gathers(owner) },
                set: { ExtensionTabGroups.setGathers($0, owner: owner, name: name) }))
        }
        Button("Archive All Tabs in Folder") { store.archiveFolder(folder.id, in: shape) }
            .disabled(store.isFolderLocked(folder.id) || store[keyPath: shape].tabs(in: folder.id).isEmpty)
        Divider()
        // Arc calls this Delete Folder; Dissolve says the tabs stay.
        Button("Dissolve Folder") { store.deleteFolder(folder.id, in: shape) }
            .disabled(store.isFolderLocked(folder.id))
    }
}

/// See `dragPayload`: published on the next turn so starting the drag does not re-render the
/// row out from under it.
@MainActor private func folderDragPayload(_ folder: Folder) -> NSItemProvider {
    Dragging.shared.session = UUID()
    let id = folder.id
    // All four set, for the reason `dragPayload` sets all of its: a flag left behind by a
    // drag that ended outside every target outlives the gesture otherwise.
    DispatchQueue.main.async {
        Motion.list {
            Dragging.shared.folder = id
            Dragging.shared.tab = nil
            Dragging.shared.tabs = []
        }
    }
    return NSItemProvider(object: id.uuidString as NSString)
}

/// The drop target a tab row does not need: three zones instead of two, because a folder has
/// an inside. The middle half takes the thing in; the quarter at each edge reorders beside
/// it, the way `TabDrop` does.
private struct FolderDrop: DropDelegate {
    let store: TabStore
    let folder: Folder
    let shape: ReferenceWritableKeyPath<TabStore, Pins>
    var marker: SidebarDropMarker?
    @Binding var zone: FolderZone?

    func validateDrop(info: DropInfo) -> Bool {
        // A folder from either section, in or beside this one — except a live folder from
        // the other, which stays where its source can keep filling it. See `TabStore.canDrag`.
        if let dragged = Dragging.shared.folder {
            return dragged != folder.id && store.canDrag(folder: dragged, into: shape)
        }
        return Dragging.shared.tab != nil
    }
    func dropEntered(info: DropInfo) { track(info) }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard Dragging.shared.active else { return DropProposal(operation: .cancel) }
        track(info)
        return DropProposal(operation: .move)
    }
    func dropExited(info: DropInfo) { zone = nil }

    func performDrop(info: DropInfo) -> Bool {
        store.feedback.withoutArrivalHighlight { commitDrop(info: info) }
    }

    private func commitDrop(info: DropInfo) -> Bool {
        let where_ = which(info)
        zone = nil
        let fromPane = Dragging.shared.fromPane
        let (tabs, dragged) = Dragging.shared.takeAll()      // see `TabDrop.performDrop`
        if let dragged {
            guard dragged != folder.id, store.canDrag(folder: dragged, into: shape)
            else { return false }
            InteractionSounds.play(.snap)
            switch where_ {
            case .inside: store.move(folder: dragged, into: folder.id, in: shape)
            default: store.move(folder: dragged, next: folder.id.uuidString,
                                after: where_ == .after, in: shape)
            }
            return true
        }
        guard !tabs.isEmpty else { return false }
        InteractionSounds.play(.snap)
        let moving = landTabs(tabs, fromPane: fromPane, in: store)
        // Every row lands next to the *folder*, not next to the one before it, so a run
        // dropped below one has to be laid down bottom-first to come out in the order it
        // was drawn. Into the folder, and above it, in-order is already right.
        switch where_ {
        case .inside: moving.forEach { store.move($0, into: folder.id, in: shape) }
        case .before: moving.forEach { store.drop($0, beside: folder.id, after: false, in: shape) }
        case .after:  moving.reversed().forEach {
            store.drop($0, beside: folder.id, after: true, in: shape)
        }
        }
        // A tab takes the folder's own section, in it or beside it. See `TabDrop.performDrop`.
        store.selectionLanded(tabs, in: shape == \TabStore.todayShape ? .today : .pinned)
        return true
    }

    private func track(_ info: DropInfo) {
        zone = which(info)
        // Before and after tap from the drawn line (`SidebarDropMarker`); inside has none.
        if zone == .inside { TrackpadHaptics.snap(to: "folder-\(folder.id)") }
        marker?.offer(zone == .inside ? nil : folder.id.uuidString,
                      session: Dragging.shared.session)
    }

    private func which(_ info: DropInfo) -> FolderZone {
        switch (info.location.y - Look.rowGap / 2) / Look.rowHeight {
        case ..<0.25: .before
        case 0.75...: .after
        default: .inside
        }
    }
}

// MARK: - Rows

/// Every clickable line in the sidebar: an icon, a title, and whatever the row wants on the
/// trailing edge. One shape so the list reads as one list.
package struct SidebarRow<Leading: View, Label: View, Trailing: View>: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.feel02PressFeedbackEnabled) private var interactiveSurface
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let selected: Bool
    /// In a multi-select. It wears the same fill as `selected` — a selection is a selection —
    /// and the row that is *also* `selected` is picked out by an accent hairline, so the
    /// list still says which of the ticked tabs is the one on screen.
    var ticked = false
    /// Freeze the picked-up row in its pointer-hovered appearance.
    var held = false
    /// Secondary rather than primary type: "New Tab" is an action among places, and Arc
    /// sets it a step quieter than the tabs around it.
    var dimmed = false
    var keyboardEnabled = true
    var labelSpacing: CGFloat = Look.rowSpacing
    var hoverLeadingInset: CGFloat = 0
    var hoverHighlight = true
    var trailingInset: CGFloat = Look.rowTrailingInset
    var hoverChanged: (Bool) -> Void = { _ in }
    let action: () -> Void
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let label: () -> Label
    @ViewBuilder let trailing: () -> Trailing
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    @Environment(\.ghostTileMorph) private var morph

    /// The memberwise initializer, spelled out so VaneWindows' welcome preview can draw rows.
    package init(selected: Bool, ticked: Bool = false, held: Bool = false, dimmed: Bool = false,
                 keyboardEnabled: Bool = true, labelSpacing: CGFloat = Look.rowSpacing,
                 hoverLeadingInset: CGFloat = 0, hoverHighlight: Bool = true,
                 trailingInset: CGFloat = Look.rowTrailingInset,
                 hoverChanged: @escaping (Bool) -> Void = { _ in }, action: @escaping () -> Void,
                 @ViewBuilder leading: @escaping () -> Leading, @ViewBuilder label: @escaping () -> Label,
                 @ViewBuilder trailing: @escaping () -> Trailing) {
        self.selected = selected; self.ticked = ticked; self.held = held; self.dimmed = dimmed
        self.keyboardEnabled = keyboardEnabled; self.labelSpacing = labelSpacing
        self.hoverLeadingInset = hoverLeadingInset; self.hoverHighlight = hoverHighlight
        self.trailingInset = trailingInset; self.hoverChanged = hoverChanged; self.action = action
        self.leading = leading; self.label = label; self.trailing = trailing
    }

    package var body: some View {
        if interactiveSurface {
            surface
                .modifier(Feel02PressFeedback(enabled: keyboardEnabled && !held, hoverChanged: { next in
                    if hovering != next { hovering = next; hoverChanged(next) }
                }))
                .contentShape(.rect)
                .onGeometryChange(for: CGRect?.self) { [tracksFrame = hovering] in
                    tracksFrame ? $0.frame(in: .global) : nil
                } action: { previous, next in
                    // AppKit may omit an exit when disclosure/scrolling moves a
                    // hovered row away from a stationary pointer. Unhovered rows
                    // do not need global frame tracking during every scroll frame.
                    guard let previous, let next, previous != next else { return }
                    hovering = false
                }
                .onDisappear { hovering = false }
                .onChange(of: isEnabled) { _, enabled in if !enabled { hovering = false } }
                .onTapGesture { InteractionSounds.play(.press); action() }
                .vaneKeyboardAction(enabled: keyboardEnabled && !held, action: action)
                .environment(\.rowHovering, isEnabled && (held || hovering))
        } else {
            // Frozen swipe surfaces share the pixels, without installing focus,
            // pointer and keyboard handlers for each invisible row.
            surface.environment(\.rowHovering, held)
        }
    }

    private var surface: some View {
        // Spacing sits only between the icon and the title. The title runs straight up to
        // the trailing controls, whose pressable squares already hold their glyphs clear.
        HStack(spacing: 0) {
            leading().opacity(morph == nil ? 1 : 0)
                .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovering)
                .vaneMotionPolicy()
            // Every tab title in the same ink, selected or not — Arc's list is one grey on
            // dark all the way down, and the selection is the fill, not a change of ink.
            label().font(Look.rowTitle).lineLimit(1)
                .foregroundStyle(dimmed ? Look.inkTertiary : Look.inkPrimary)
                .opacity(1 - (morph?.progress ?? 0))
                .padding(.leading, labelSpacing)
            Spacer(minLength: 0)
            trailing().opacity(1 - (morph?.progress ?? 0))
                .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: hovering)
                .vaneMotionPolicy()
        }
        .padding(.leading, Look.rowInset)
        .padding(.trailing, trailingInset)
        .frame(width: morph?.width, height: morph?.height ?? Look.rowHeight)
        .background {
            // Mac style: the selected row is a Liquid Glass capsule, as in Safari's sidebar.
            if glassSelected {
                MacRowGlass(radius: highlightRadius)
                    .opacity(1 - (morph?.progress ?? 0))
            }
        }
        .background {
            RoundedRectangle(cornerRadius: highlightRadius)
                // Fade one ink colour rather than interpolating toward transparent black.
                .fill(Look.ink(1))
                .padding(.leading, selected || ticked ? 0 : hoverLeadingInset)
                .opacity(highlightOpacity * (1 - (morph?.progress ?? 0)))
                // Clear the old highlight promptly as the pointer moves to another row.
                // Titles, inline editors and hit targets keep their final geometry.
                .animation(reduceMotion || batterySaver.isActive ? nil
                           : .easeOut(duration: UIAnimation.feedback.duration(highlightOpacity == 0 ? 0.08 : 0.12)),
                           value: highlightOpacity)
                .id(reduceMotion || batterySaver.isActive)
        }
        .hairline(radius: highlightRadius, ticked && selected
                  ? chromeTheme.selectedEdge.opacity(1 - (morph?.progress ?? 0)) : .clear)
        .overlay {
            if let morph {
                leading()
                    .scaleEffect(Motion.reduced ? 1 : 1 + 0.07 * morph.progress)
                    .position(x: morph.iconX, y: morph.height / 2)
            }
        }
    }

    private var highlightOpacity: Double {
        if glassSelected { return 0 }
        return selected || ticked ? Look.selectedAlpha : ((held || hovering) && hoverHighlight ? Look.hoveredAlpha : 0)
    }

    private var glassSelected: Bool { Look.mac && (selected || ticked) }

    /// Mac style rounds a row's highlight into a capsule; Arc's is a rounded rectangle.
    private var highlightRadius: CGFloat {
        Look.mac ? (morph?.height ?? Look.rowHeight) / 2 : Look.pillRadius
    }
}

/// A symbol in a favicon's box, so a row led by a glyph lines its title up with the tab
/// titles around it.
package struct GlyphBox: View {
    let name: String
    package init(name: String) { self.name = name }
    package var body: some View { Image(systemName: name).frame(width: Look.tileIcon) }
}

extension SidebarRow where Leading == GlyphBox, Label == Text, Trailing == EmptyView {
    package init(icon: String, title: String, selected: Bool, dimmed: Bool = false,
         action: @escaping () -> Void) {
        self.init(selected: selected, dimmed: dimmed, action: action,
                  leading: { GlyphBox(name: icon) },
                  label: { Text(title) },
                  trailing: { EmptyView() })
    }
}

/// Whether the row a view sits in is hovered, so a close button can appear without every
/// row needing its own hover plumbing.
private struct RowHoveringKey: EnvironmentKey { static let defaultValue = false }
/// The pull request a pinned row stands for, set by `PinnedRow` on the rows a live folder
/// owns. nil everywhere else, which is every other row in the app.
private struct LivePRKey: EnvironmentKey { static let defaultValue: GitHub.Row? = nil }
/// The sidebar's geometry group (see `Sidebar.strip`). nil outside the sidebar — the
/// Library's rows are not in it.
private struct StripKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
extension EnvironmentValues {
    @Entry fileprivate var hasBranchDisclosure = false
    @Entry fileprivate var hiddenBranchTabs = 0
    fileprivate var rowHovering: Bool {
        get { self[RowHoveringKey.self] }
        set { self[RowHoveringKey.self] = newValue }
    }
    var livePR: GitHub.Row? {
        get { self[LivePRKey.self] }
        set { self[LivePRKey.self] = newValue }
    }
    fileprivate var strip: Namespace.ID? {
        get { self[StripKey.self] }
        set { self[StripKey.self] = newValue }
    }
}

extension View {
    /// A native row host owns its focus, presentation and window lifecycle.
    /// Copy only the public appearance and Vane row context across that boundary;
    /// replacing EnvironmentValues wholesale also replaces SwiftUI's FocusStore.
    func nativeSidebarPublicEnvironment(_ inherited: NativeSidebarRowEnvironment) -> some View {
        modifier(NativeSidebarPublicEnvironment(inherited: inherited))
    }

    /// A tab's place in the strip's geometry group, when it is in one.
    @ViewBuilder fileprivate func inStrip(_ id: Tab.ID, _ ns: Namespace.ID?) -> some View {
        if let ns { matchedGeometryEffect(id: id, in: ns) } else { self }
    }
}

/// What a section hands its native rows, copied out value by value. The `EnvironmentValues`
/// SwiftUI gives a native view stays live: a stored one answers with today's values, so
/// comparing it against the next update always found nothing changed, and rows kept the old
/// Light or Dark Mode's ink. Keep the fields in step with `NativeSidebarPublicEnvironment`.
struct NativeSidebarRowEnvironment {
    let spaceChromeTheme: SpaceChromeTheme
    let sidebarDropMarker: SidebarDropMarker?
    let feedbackOcclusionScope: FeedbackOcclusionScope?
    let feel02PressFeedbackEnabled: Bool
    let sidebarRetainsControls: Bool
    fileprivate let strip: Namespace.ID?
    let ghostTileMorph: GhostTileMorph?
    let sidebarDragPreview: SidebarDragPreview?
    let colorScheme: ColorScheme
    let displayScale: CGFloat
    let layoutDirection: LayoutDirection
    let locale: Locale
    let font: Font?
    let dynamicTypeSize: DynamicTypeSize
    let legibilityWeight: LegibilityWeight?
    let controlSize: ControlSize
    let isEnabled: Bool
    let multilineTextAlignment: TextAlignment
    let lineSpacing: CGFloat
    let lineLimit: Int?
    let truncationMode: Text.TruncationMode
    let minimumScaleFactor: CGFloat
    // Read by the native owner itself, not by the rows.
    let accessibilityReduceMotion: Bool
    var sidebarNativeReadinessScope: SidebarNativeReadinessScope?
    var sidebarNativeReadinessOwnerID: UUID?

    init(_ values: EnvironmentValues = EnvironmentValues()) {
        spaceChromeTheme = values.spaceChromeTheme
        sidebarDropMarker = values.sidebarDropMarker
        feedbackOcclusionScope = values.feedbackOcclusionScope
        feel02PressFeedbackEnabled = values.feel02PressFeedbackEnabled
        sidebarRetainsControls = values.sidebarRetainsControls
        strip = values.strip
        ghostTileMorph = values.ghostTileMorph
        sidebarDragPreview = values.sidebarDragPreview
        colorScheme = values.colorScheme
        displayScale = values.displayScale
        layoutDirection = values.layoutDirection
        locale = values.locale
        font = values.font
        dynamicTypeSize = values.dynamicTypeSize
        legibilityWeight = values.legibilityWeight
        controlSize = values.controlSize
        isEnabled = values.isEnabled
        multilineTextAlignment = values.multilineTextAlignment
        lineSpacing = values.lineSpacing
        lineLimit = values.lineLimit
        truncationMode = values.truncationMode
        minimumScaleFactor = values.minimumScaleFactor
        accessibilityReduceMotion = values.accessibilityReduceMotion
        sidebarNativeReadinessScope = values.sidebarNativeReadinessScope
        sidebarNativeReadinessOwnerID = values.sidebarNativeReadinessOwnerID
    }
}

struct NativeSidebarPublicEnvironment: ViewModifier {
    let inherited: NativeSidebarRowEnvironment

    /// Whether `a` and `b` hand the rows the same values, `isEnabled` aside. Keep in
    /// step with `body`.
    static func sameRowValues(_ a: NativeSidebarRowEnvironment, _ b: NativeSidebarRowEnvironment) -> Bool {
        a.spaceChromeTheme == b.spaceChromeTheme && a.sidebarDropMarker === b.sidebarDropMarker
            && a.feedbackOcclusionScope === b.feedbackOcclusionScope
            && a.feel02PressFeedbackEnabled == b.feel02PressFeedbackEnabled
            && a.sidebarRetainsControls == b.sidebarRetainsControls && a.strip == b.strip
            && a.ghostTileMorph?.progress == b.ghostTileMorph?.progress
            && a.ghostTileMorph?.rowWidth == b.ghostTileMorph?.rowWidth
            && a.ghostTileMorph?.tileWidth == b.ghostTileMorph?.tileWidth && a.sidebarDragPreview === b.sidebarDragPreview
            && a.colorScheme == b.colorScheme && a.displayScale == b.displayScale
            && a.layoutDirection == b.layoutDirection && a.locale == b.locale && a.font == b.font
            && a.dynamicTypeSize == b.dynamicTypeSize && a.legibilityWeight == b.legibilityWeight
            && a.controlSize == b.controlSize && a.multilineTextAlignment == b.multilineTextAlignment
            && a.lineSpacing == b.lineSpacing && a.lineLimit == b.lineLimit
            && a.truncationMode == b.truncationMode && a.minimumScaleFactor == b.minimumScaleFactor
    }

    func body(content: Content) -> some View {
        content
            .environment(\.spaceChromeTheme, inherited.spaceChromeTheme)
            .tint(inherited.spaceChromeTheme.accent)
            .accentColor(inherited.spaceChromeTheme.accent)
            .environment(\.sidebarDropMarker, inherited.sidebarDropMarker)
            .environment(\.feedbackOcclusionScope, inherited.feedbackOcclusionScope)
            .environment(\.feel02PressFeedbackEnabled, inherited.feel02PressFeedbackEnabled)
            .environment(\.sidebarRetainsControls, inherited.sidebarRetainsControls)
            .environment(\.strip, inherited.strip)
            .environment(\.ghostTileMorph, inherited.ghostTileMorph)
            .environment(\.sidebarDragPreview, inherited.sidebarDragPreview)
            .environment(\.colorScheme, inherited.colorScheme)
            .environment(\.displayScale, inherited.displayScale)
            .environment(\.layoutDirection, inherited.layoutDirection)
            .environment(\.locale, inherited.locale)
            .environment(\.font, inherited.font)
            .environment(\.dynamicTypeSize, inherited.dynamicTypeSize)
            .environment(\.legibilityWeight, inherited.legibilityWeight)
            .environment(\.controlSize, inherited.controlSize)
            .environment(\.isEnabled, inherited.isEnabled)
            .environment(\.multilineTextAlignment, inherited.multilineTextAlignment)
            .environment(\.lineSpacing, inherited.lineSpacing)
            .environment(\.lineLimit, inherited.lineLimit)
            .environment(\.truncationMode, inherited.truncationMode)
            .environment(\.minimumScaleFactor, inherited.minimumScaleFactor)
    }
}

/// Common divider geometry and control styling for the live list and incoming preview.
struct SidebarTidySurface<Actions: View>: View {
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 6) {
            Hairline()
            actions()
        }
        .buttonStyle(TactileButtonStyle())
        .font(Look.sectionCaption)
        .foregroundStyle(Look.inkTertiary)
        .padding(.horizontal, Look.rowInset)
        // Split the section gap equally around the divider, accounting for the stack gap.
        .frame(height: Look.tidyRow)
        .padding(.vertical, Look.sectionGap / 2 - Look.rowGap)
    }
}

/// The divider is absent when Today is empty. Otherwise, it keeps Clear visible for
/// a pile of Today tabs and reveals it while the pointer is over the sidebar.
/// Tidy follows its own threshold and preference. The line shortens as controls appear
/// without moving the rows above or below it.
private struct TidyRow: View {
    @Environment(\.sidebarDropMarker) private var dropMarker
    @EnvironmentObject var store: TabStore
    /// The one thing that says a tidy is in flight, for this window. See `TidyProgress`.
    @ObservedObject private var progress = TidyProgress.shared
    /// Set while a tab that this would actually move is over the divider. See below.
    @State private var lit: Landing.Band?
    @State private var hovering = false
    @Environment(\.sidebarPointer) private var sidebarPointer
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Counted once: it reads every tab, and this body runs on each store publication.
        let today = TidyTabs.todayCount(store)
        let offering = TidyTabs.offersClear(today: today, hovering: hovering || sidebarPointer?.inside == true)
        let tidy = TidyTabs.control(today: today, threshold: TidyTabs.threshold, enabled: TidyTabs.enabled,
                                    running: progress.isRunning(store))
        SidebarTidySurface {
            switch tidy {
            case .hidden:
                EmptyView()
            case .tidy:
                // The menu item owns the tidy's cancellation and its "undo" bookkeeping —
                // this is the same closure, not a second copy of it.
                Button { Keybindings.actions[.tidyTabs]?() } label: { SidebarTidyLabel() }
                    .nativeSidebarKeyboardControl()
                    .vaneTooltip("Tidy Tabs", hint: "Group tabs into folders", shortcut: Keybindings.binding(for: .tidyTabs).display)
                    .accessibilityLabel("Tidy Tabs")
            case .tidying:
                // The word "Tidy", replaced in place by a spinner — the row keeps its height
                // and the hairline beside it simply grows back into the room the word gave
                // up, with the list's own animation. It does not take a press: a second Tidy
                // cancels, and the routes to that are the menu item, its shortcut and the
                // command bar, which is where the run lives.
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(Look.tidySpinnerScale)
                    .frame(height: Look.tidyRow)
                    .vaneTooltip("Tidying Tabs…")
                    .accessibilityLabel("Tidying tabs")
            }
            if offering {
                if tidy != .hidden { Text("|").foregroundStyle(Look.inkQuiet) }
                Button { clear() } label: { SidebarClearLabel() }
                    .nativeSidebarKeyboardControl()
                    .vaneTooltip("Clear Today", hint: "Move today’s tabs to the Archive", shortcut: Keybindings.binding(for: .clearTabs).display)
                    .accessibilityLabel("Clear Tabs")
            }
        }
        .animation(reduceMotion ? nil : Look.feedback, value: offering)
        .animation(reduceMotion ? nil : Look.list, value: tidy)
        .vaneMotionPolicy()
        // The divider is the end of the Pinned list, so a tab let go on it pins, at the end
        // — otherwise the band between the last pinned row and the New Tab row is a hole a
        // drag can be released into and have nothing happen. It is also the whole of an
        // empty Pinned section's drop target: the section itself draws nothing, and a well
        // conjured into the stack mid-drag would shift every row below it by a pitch.
        //
        // The line goes at the top, where the last pinned row ends and the drop will land.
        // Its own state, per row and per window: `Dragging` is process-wide, and a drag in
        // one window must not light the divider in another.
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .overlay(alignment: .top) { DropLine(on: lit != nil, axis: .vertical, target: "pinned-end") }
        .onDrop(of: [.plainText],
                delegate: TabDrop(store: store, target: nil, into: .pinned,
                                  axis: .horizontal, extent: 0, marker: dropMarker,
                                      markerTarget: "pinned-end", side: $lit))
    }

    /// The menu item owns this too, so both routes archive rather than destroy.
    private func clear() { Keybindings.actions[.clearTabs]?() }
}

private struct NewTabRow: View {
    @Environment(\.sidebarDropMarker) private var dropMarker
    @ChromeObserved var store: TabStore
    /// Set while a tab can land at the head of Today, outside its folders.
    @State private var lit: Landing.Band?

    var body: some View {
        SidebarRow(icon: "plus", title: "New Tab", selected: false, dimmed: true) { store.newTab(nil) }
            // This row heads Today: tabs land directly under it, outside every folder,
            // including tabs already in Today. The line marks that gap at the bottom.
            .overlay(alignment: .bottom) { DropLine(on: lit != nil, axis: .vertical, target: "today-head") }
            .onDrop(of: [.plainText],
                    delegate: TabDrop(store: store, target: nil, into: .today,
                                      axis: .horizontal, extent: 0, marker: dropMarker,
                                      markerTarget: "today-head", side: $lit))
            .vaneTooltip("New Tab", shortcut: Keybindings.binding(for: .newTab).display)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("New Tab")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { store.newTab(nil) }
    }
}

/// Permanent room below the last Today row. The drop target owns hover here, so it must
/// also report window-drag ground; during a tab drag the line marks the insertion point.
private struct TodayEndDropArea: View {
    @Environment(\.sidebarDropMarker) private var dropMarker
    @ChromeObserved var store: TabStore
    @State private var lit: Landing.Band?

    var body: some View {
        WindowDragArea()
            .frame(maxWidth: .infinity, minHeight: Look.rowHeight)
            .contentShape(.rect)
            .overlay(alignment: .top) { DropLine(on: lit != nil, axis: .vertical, target: "today-end") }
            .onDrop(of: [.plainText],
                    delegate: TabDrop(store: store, target: nil, into: .today, atEnd: true,
                                      axis: .horizontal, extent: 0, marker: dropMarker,
                                      markerTarget: "today-end", side: $lit))
            .accessibilityHidden(true)
    }
}

private struct OpenTabs: View {
    /// Today's folders are in `todayShape`, which this still hears in full.
    @SidebarMembershipObserved var store: TabStore
    @State private var rowsCache = Feel02SidebarRowsCache()

    var body: some View {
        let snapshot = rowsCache.resolve(in: store, shape: store.todayShape)
        // Drawn from `store.todayShape`, exactly as Pinned is drawn from `store.pins`: a
        // tidy's folders live here now, and a folder is not a tab. Only the entries that
        // actually draw a row are counted — a pane that is not its split's lead, and an
        // entry whose tab has gone, draw nothing. See `PinnedSection`.
        SidebarSectionRows(store: store, snapshot: snapshot, readinessSection: "today", pullRequests: [],
                           transition: .todayRow) { row, _, _ in
            ShapeRow(store: store, row: row.visible, tab: row.tab, shape: \.todayShape)
        }
        // A container of rows, so VoiceOver reads this as a tab list and steps through the
        // tabs instead of announcing an anonymous stack.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Today")
        .accessibilityValue("\(snapshot.todayCount) open")
        .accessibilityHint("Command 1 through 8 selects a tab, Command 9 the last one.")
        .accessibilityAction(named: "Search Tabs") { store.palette = .tabs }
        .accessibilityAction(named: "New Tab") { store.newTab(nil) }
    }
}

/// One line of the strip: a tab's row — unless the tab is a pane of a split, in which case
/// the split owns one row between all of its panes and draws it where its first pane sits.
private struct StripRow: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.sidebarDropMarker) private var dropMarker
    let store: TabStore
    let tab: Tab
    /// The split this tab is a pane of, and whether it is the pane that draws the row.
    let split: Split?
    let lead: Bool
    @State private var side: Landing.Band?
    /// Which half of the row a split would open on, while the pointer is over its middle.
    @State private var half: Landing.Side?
    /// The row's own width, so the drop can say which half of it the pointer is in. Measured
    /// rather than worked out from `SidebarWidth`: a pinned row inside a folder is stepped
    /// in, and its middle is not the sidebar's.
    @State private var width = Look.sidebarWidth
    /// Which way the window reads. A right-to-left one draws the leading pane on the right,
    /// so the answer mirrors — `DropInfo.location` is in the row's own coordinate space,
    /// which counts up to the right whichever way the window reads, while the alignment the
    /// half is drawn with mirrors itself.
    @Environment(\.layoutDirection) private var direction

    var body: some View {
        Group {
            if let split {
                // The transition stays on the row, not on the Group: a pane that is not the
                // lead draws nothing, and a height pinned around nothing is a phantom row.
                if lead {
                    SplitRow(store: store, split: split, lead: tab)
                        .transition(tab.kind == .today ? .todayRow : .rowCollapse)
                }
            } else {
                TabRow(store: store, tab: tab)
                    .transition(tab.kind == .today ? .todayRow : .rowCollapse)
            }
        }
        .onChange(of: isEnabled) { _, enabled in if !enabled { side = nil; half = nil } }
        .lifted(tab.id)
        .modifier(TabArrivalFeedback(feedback: store.feedback, id: tab.id))
        // One drop target for the row, whichever of the two draws it: a split is one item in
        // the strip, so it reorders and takes drops exactly as a tab does.
        //
        // The insertion line stays visible until release; hovering leaves every row in place.
        .overlay(alignment: side == .after ? .bottom : .top) {
            DropLine(on: side == .before || side == .after, axis: .vertical, target: tab.id.uuidString)
                .offset(y: side == .after ? Look.rowGap / 2 : -Look.rowGap / 2)
        }
        // "Drop it on this one and the two go side by side." A ring rather than a fill: a
        // selected row is already filled, and a row that changed size under the pointer
        // would move the thing being aimed at. Inside the ring, the half the dragged tab
        // will take is filled — the row is a small picture of the split it is offering, so
        // which side it opens on is answered before the button comes up rather than after.
        //
        // Opacity, not an `if`: the ring fades in and out where it stands rather than being
        // cut into and out of the tree, and the half under it slides across as the pointer
        // crosses the middle instead of blinking. `.leading`/`.trailing` are the window's,
        // not the screen's — SwiftUI mirrors them under a right-to-left layout, which is
        // exactly the mirror `Landing.side` puts into the answer.
        .overlay {
            Color.clear
                .overlay(alignment: half == .trailing ? .trailing : .leading) {
                    Rectangle().fill(chromeTheme.dropHalf).frame(width: width / 2)
                }
                .clipShape(.rect(cornerRadius: Look.pillRadius))
                .overlay {
                    RoundedRectangle(cornerRadius: Look.pillRadius)
                        .strokeBorder(.tint, lineWidth: Look.dropLine)
                }
                .opacity(side == .onto ? 1 : 0)
                .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .padding(.vertical, Look.rowGap / 2)
        .onDrop(of: [.plainText],
                delegate: TabDrop(store: store, target: tab, into: tab.kind,
                                  axis: .vertical, extent: width, verticalInset: Look.rowGap / 2,
                                  marker: dropMarker, markerTarget: tab.id.uuidString, side: $side, half: $half,
                                  rtl: direction == .rightToLeft))
        .padding(.vertical, -Look.rowGap / 2)
    }
}

/// A split as one sidebar row, in Arc's shape: the panes' favicons overlapping where a
/// favicon goes, and the active pane's title.
///
/// ponytail: no rename and no pin. Arc lets you name a split and pin it; Vane's row is a way
/// back into the split and nothing more — the panes keep their own names, and closing the
/// last-but-one pane hands the row back to the tab it was. Upgrade path: give `Split` a title
/// and a `TabKind` of its own and it becomes a fourth kind of strip item.
private struct SplitRow: View {
    @SidebarMembershipObserved var store: TabStore
    let split: Split
    /// The pane whose place in the strip this row stands in — what a drag of the row moves
    /// and what a drop beside it lands next to.
    let lead: Tab
    @State private var dragWidth = Look.sidebarWidth - Look.inset * 2
    @Environment(\.strip) private var strip
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let panes = split.tabs.compactMap { id in store.tabs.first { $0.id == id } }
        let selected = split.tabs.contains { $0 == store.current }
        // The split's one row stands for its lead pane in the strip, so that is the id the
        // selection holds — the other panes have no row to tick.
        let ticked = store.selection.contains(lead.id)
        let active = panes.first { $0.id == split.activeTab } ?? panes.first
        let title = active.map { TidyTitles.title(for: $0) } ?? "Split View"
        // Arc's split row: one row-height container with a pill per pane in it, side by
        // side and sharing the width. Not `SidebarRow` — a row with one title is the wrong
        // shape for a split, which has as many titles as it has panes.
        PaneStrip(store: store, split: split, panes: panes, selected: selected, ticked: ticked)
        // Everything a tab's row does with a drag, keyed on the pane whose place this is: a
        // split is one item in the strip, so it reorders and takes drops like one.
        .inStrip(lead.id, strip)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { dragWidth = $0 }
        .onDrag {
            dragPayload(lead, in: store,
                        ghost: AnyView(PaneStrip(store: store, split: split, panes: panes,
                                                selected: selected, ticked: ticked, held: true)
                            .environment(\.colorScheme, colorScheme)), ghostWidth: dragWidth)
        } preview: {
            if store.sidebarDragPreview == nil || (ticked && store.selection.count > 1) {
                PaneStrip(store: store, split: split, panes: panes,
                          selected: selected, ticked: ticked, held: true)
                    .frame(width: dragWidth)
                    .environment(\.colorScheme, colorScheme)
            } else { Color.clear.frame(width: 1, height: 1) }
        }
        // A ticked split row is one of several selected rows, and is about all of them —
        // exactly as `TabRow` is.
        .contextMenu {
            if ticked, store.selection.count > 1 {
                BulkMenu(store: store, count: store.selection.count, kind: lead.kind)
                SidebarExtensionMenu(store: store, tab: active)
            } else {
                SplitMenu(store: store, split: split)
            }
        }
        // A container of panes, not one flattened row: each pill is a page you can go to,
        // and VoiceOver should be able to step through them and say which is showing. What
        // belongs to the split rather than to any one pane — how many panes there are, and
        // the things that rearrange or end them — stays here, on the container.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Split View")
        .accessibilityValue(axValue(panes.count, title, ticked))
        .accessibilityAddTraits(selected || ticked ? .isSelected : [])
        .accessibilityAction(named: "Next Pane") { store.focusNextPane() }
        .accessibilityAction(named: "Swap") { store.swapPanes(split) }
        .accessibilityAction(named: "Rotate Split") { store.rotateSplit(split) }
        .accessibilityAction(named: "Separate All Tabs") { store.separateSplit(split) }
        .accessibilityAction(named: "Close Pane") {
            if let active { store.close(active.id) }
        }
    }
}

extension SplitRow {
    /// Split out because the body stopped type-checking in reasonable time with one more
    /// string term in it.
    fileprivate func axValue(_ panes: Int, _ title: String, _ ticked: Bool) -> String {
        "\(panes) panes, showing \(title)" + selectionSuffix(ticked, store.selection.count)
    }
}

/// The right-click menu on a split's row, in Arc's order: the split as a whole, then each
/// pane's own options under "Tab Options", then the row's place in the sidebar.
struct SplitMenu: View {
    let store: TabStore
    let split: Split

    var body: some View {
        let panes = split.tabs.compactMap { id in store.tabs.first { $0.id == id } }
        let lead = panes.first { $0.id == split.activeTab } ?? panes.first
        let urls = panes.compactMap(\.currentURL)
        ShareLink(items: urls) { Text("Share Split View…") }
            .disabled(urls.isEmpty)
        Divider()
        Button("Separate All Tabs") { store.separateSplit(split) }
        // A blank pane with the search bar up, as ⌃⇧= makes.
        Button("Add Tab…") {
            store.focusPane(split.tabs.last ?? split.activeTab)
            store.addSplit()
        }
        .disabled(split.isFull)
        RotateSplitButton(store: store, tab: split.activeTab)
        Divider()
        Section("Tab Options") {
            ForEach(panes) { pane in
                Menu {
                    PaneOptions(store: store, tab: pane)
                } label: {
                    if let icon = pane.favicon { Image(nsImage: icon) }
                    Text(TidyTitles.title(for: pane))
                }
            }
        }
        Divider()
        if let lead {
            Button("Rename…") { store.renamingTab = lead.id }
            Divider()
            Button("Duplicate") { TabActions.duplicate(lead, in: store) }
                .disabled(lead.currentURL == nil)
            Menu("Move To") {
                ForEach(TabKind.allCases.filter { $0 != lead.kind && !(store.isPrivate && $0 == .favourite) }, id: \.self) { kind in
                    Button(TabMenu.name(kind)) { split.tabs.forEach { store.move($0, to: kind) } }
                }
            }
        }
        Divider()
        Button("Archive Item") { store.closeSplit(split) }
        if let lead, lead.kind == .today {
            Button("Archive Tabs Below") {
                guard let i = store.tabs.lastIndex(where: { split.contains($0.id) }) else { return }
                let below = store.tabs[(i + 1)...].filter { $0.kind == .today && !split.contains($0.id) }
                store.archiveToday(below.map(\.id))
                axAnnounce("Archived \(below.count) tab\(below.count == 1 ? "" : "s").")
            }
        }
        SidebarExtensionMenu(store: store, tab: lead)
    }
}

/// One pane's options inside a split's row menu: Arc's "Tab Options" submenu.
private struct PaneOptions: View {
    let store: TabStore
    @ObservedObject var tab: Tab

    var body: some View {
        Button("Separate from Split View") { store.dropPane(tab.id) }
        Divider()
        if let url = tab.currentURL {
            ShareLink(item: url) { Text("Share") }
        }
        Button(TabAudio.isMuted(tab) ? "Unmute" : "Mute") { TabAudio.toggleMute(tab) }
            .disabled(!tab.audible && !TabAudio.isMuted(tab))
        Button("Copy Link") { copy(tab.currentURL?.absoluteString) }
            .disabled(tab.currentURL == nil)
        Button("Copy Link as Markdown") {
            copy(tab.currentURL.map { "[\(TidyTitles.title(for: tab))](\($0.absoluteString))" })
        }
        .disabled(tab.currentURL == nil)
        Divider()
        Button("Archive Item") { store.archive(tab.id, asPane: true) }
    }

    private func copy(_ text: String?) {
        guard let text else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        axAnnounce("Link copied.")
    }
}

/// The title and secondary line share one label, so both truncate within the row.
struct LivePRTitle: View {
    let title: String
    var reveal = TitleReveal()
    var pr: GitHub.Row?
    var developerEndpoint: String? = nil
    var returnCaption = false
    var returnCaptionSeparating = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ShimmerTitle(title: title, reveal: reveal)
            if returnCaption {
                Text(returnCaptionSeparating ? "Separate From Pinned Tab" : "Back to Pinned URL")
                    .font(Look.small)
                    .foregroundStyle(Look.inkTertiary)
                    .transition(.offset(y: 4).combined(with: .opacity))
            } else if let developerEndpoint {
                Text(developerEndpoint)
                    .font(Look.small)
                    .foregroundStyle(Look.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if let pr, !pr.subtitle.isEmpty {
                Text(pr.subtitle)
                    .font(Look.small)
                    .foregroundStyle(Look.inkTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }
}

/// What a row draws from a tab that the tab does not publish by itself: its tidied name
/// and where it is. A live row hands these down from the outline's own publications, so
/// the ink under it is redrawn when they change and left alone when they have not.
struct SidebarTabFacts: Equatable {
    let title: String
    let url: URL?
    @MainActor init(_ tab: Tab) {
        title = TidyTitles.title(for: tab)
        url = tab.currentURL
    }
}

struct SidebarTabSurface: View {
    /// Not `@SidebarObserved`: see `TabRow`.
    @SliceObserved<SidebarRowSlice> var store: TabStore
    let tab: Tab
    var held = false
    @Binding var returnHovering: Bool
    var pr: GitHub.Row?
    var action: () -> Void
    var previewSelected: Bool? = nil
    var previewTicked = false
    var facts: SidebarTabFacts? = nil

    var body: some View {
        // Map window publications to the few values this row draws. The expensive
        // row subtree remains unchanged during command-field/suggestion updates.
        SidebarTabMarksReader(marks: store.rowMarks(for: tab.id)) { marks in
        SidebarTabPresentation(store: store, tab: tab, held: held, returnHovering: $returnHovering,
            pr: pr, action: action, selected: previewSelected ?? marks.selected,
            ticked: previewSelected == nil ? marks.ticked : previewTicked,
            previewing: previewSelected != nil, renaming: previewSelected == nil && store.renamingTab == tab.id,
            facts: facts)
        }
    }
}

/// Observes one row's `SidebarRowMarks` for a view that is handed its tab rather than made
/// with it, so the marks it reads are always that tab's.
private struct SidebarTabMarksReader<Content: View>: View {
    @ObservedObject var marks: SidebarRowMarks
    @ViewBuilder let content: (SidebarRowMarks) -> Content
    var body: some View { content(marks) }
}

/// Shared ink for live rows and captured rows. Captures supply their selection
/// directly instead of subscribing every hidden preview row to window mutations.
struct SidebarTabPresentation: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    var held = false
    @Binding var returnHovering: Bool
    @State private var separating = false
    var pr: GitHub.Row?
    var action: () -> Void
    let selected: Bool
    let ticked: Bool
    let previewing: Bool
    let renaming: Bool
    /// Compared, not read: a change here is what redraws this row. See `SidebarTabFacts`.
    var facts: SidebarTabFacts? = nil
    @Environment(\.hasBranchDisclosure) private var hasBranchDisclosure
    @Environment(\.ghostTileMorph) private var morph
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        let returning = tab.kind == .pinned && !tab.atHome
        let title = TidyTitles.title(for: tab)
        SidebarRow(selected: selected, ticked: ticked, held: held,
                   keyboardEnabled: !previewing && !renaming,
                   labelSpacing: returning ? 5 : Look.rowSpacing,
                   hoverLeadingInset: returning ? Look.rowInset + Look.rowIcon + Look.returnMarkerWidth : 0,
                   hoverHighlight: !returning || !returnHovering,
                   trailingInset: Look.tabRowTrailingInset,
                   hoverChanged: { [store, tab] in Predictive.rowHovered(tab, in: store, $0) },
                   action: action) {
            // Match the projected child indent without moving the row highlight.
            if hasBranchDisclosure { Color.clear.frame(width: Look.folderIndent) }
            if tab.inMeetCall {
                MeetCallIndicator(animate: !previewing && !held)
            } else {
                TabHomeIcon(store: store, tab: tab, returnHovering: held ? .constant(returnHovering) : $returnHovering,
                            rowSelected: selected, separating: separating)
            }
        } label: {
            HStack(spacing: 6) {
                // Keep the away marker visible during rename and Return hover too.
                if !previewing && !held && renaming {
                    RenameField(store: store, tab: tab, initialTitle: title)
                } else {
                    LivePRTitle(title: title, reveal: tab.titleReveal, pr: pr,
                                developerEndpoint: tab.developer ? DeveloperMode.endpoint(tab.currentURL) : nil,
                                returnCaption: returning && returnHovering,
                                returnCaptionSeparating: separating)
                        // A stable title inside a fixed slot: the growing caption stack
                        // moves the title upward without jumping the label's layout box.
                        .frame(height: Look.rowHeight)
                        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick,
                                   value: returning && returnHovering)
                        .vaneMotionPolicy()
                }
            }
        } trailing: {
            TabRowTrailing(store: store, tab: tab)
                .transformEnvironment(\.rowHovering) { if returning && returnHovering { $0 = false } }
        }
        .background {
            if let morph {
                FavoriteTileBackground(selected: selected, hovering: true, icon: tab.favicon)
                    .opacity(morph.progress)
            }
            // Only the hovered return control observes modifier changes. Holding Command
            // before entering, or pressing/releasing it without moving, gives the same action.
            if returnHovering && !previewing {
                Color.clear
                    .allowsHitTesting(false)
                    .onModifierKeysChanged(mask: .command) { _, modifiers in
                        separating = modifiers.contains(.command)
                    }
            }
        }
        .onChange(of: returnHovering) { _, hovering in
            separating = hovering && NSEvent.modifierFlags.contains(.command)
        }
        .overlay(alignment: .topTrailing) {
            // ponytail: read once, not observed; the ghost lives only for one drag.
            if let morph, tab.kind == .favourite, TabRowGlyph.favouriteGoHomeShown,
               TabRowGlyph.showsGoHome(stays: tab.stays, atHome: tab.atHome, hovering: true) {
                GoHomeGlyph(store: store, tab: tab, badge: true).padding(Look.goHomeBadgeInset).opacity(morph.progress)
            }
        }
        // Arc's hazard tape: a Developer Mode tab is marked on its row, not on the page.
        .overlay {
            if tab.developer {
                DeveloperTabBorder()
                    .opacity(1 - (morph?.progress ?? 0))
            }
        }
    }
}

/// Every outline publication reaches every mounted row. This shell maps the window's state
/// to the few values one row draws; `TabRowContent` and everything under it are rebuilt only
/// when one of those values, the tab itself or the row's environment actually changes.
private struct TabRow: View {
    /// Not `@SidebarObserved`: every row redrew for every tab opened, closed or selected.
    /// Its selection comes from `marks`, its spoken position from `TabRowSpokenState`.
    @SliceObserved<SidebarRowSlice> var store: TabStore
    @ObservedObject var tab: Tab
    @ObservedObject private var marks: SidebarRowMarks
    @ObservedObject private var release = DragRelease.shared
    /// Part of the spoken state; read here so a refreshed live folder still reaches it.
    @Environment(\.livePR) private var pr

    init(store: TabStore, tab: Tab) {
        _store = SliceObserved(wrappedValue: store)
        _tab = ObservedObject(wrappedValue: tab)
        _marks = ObservedObject(wrappedValue: store.rowMarks(for: tab.id))
    }

    var body: some View {
        let ticked = marks.ticked
        TabRowContent(store: store, tab: tab,
                      selected: marks.selected, ticked: ticked,
                      // Only a ticked row says or draws how many others are ticked with it.
                      selectionCount: marks.tickCount,
                      renaming: store.renamingTab != nil, renamingThis: store.renamingTab == tab.id,
                      facts: SidebarTabFacts(tab),
                      pane: store.split(containing: tab.id) != nil,
                      muted: TabAudio.isMuted(tab),
                      nativeDragPreview: store.sidebarDragPreview != nil,
                      released: release.count(for: tab.id))
        // Out here, not an input of the row: "tab 3 of 21" changes on every row whenever one
        // tab opens or closes, and as an input it redrew the whole list each time.
        .modifier(TabRowSpokenState(store: store, tab: tab, suffix: selectionSuffix(ticked, marks.tickCount), pr: pr))
    }
}

/// A row's spoken value, the one part of it that follows the whole outline.
private struct TabRowSpokenState: ViewModifier {
    let store: TabStore
    @ObservedObject var tab: Tab
    @ObservedObject private var outline: SidebarRowOutline
    let suffix: String
    /// An input only, so a refreshed live folder re-reads the state that speaks it.
    var pr: GitHub.Row? = nil
    init(store: TabStore, tab: Tab, suffix: String, pr: GitHub.Row? = nil) {
        self.store = store
        _tab = ObservedObject(wrappedValue: tab)
        _outline = ObservedObject(wrappedValue: store.rowOutline(for: tab))
        self.suffix = suffix
        self.pr = pr
    }
    func body(content: Content) -> some View {
        content.accessibilityValue(tabState(tab, at: outline.place, in: store) + suffix)
    }
}

private struct TabRowContent: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let selected: Bool
    let ticked: Bool
    let selectionCount: Int
    let renaming: Bool
    /// Whether this row is the one being renamed, rather than whether any is.
    let renamingThis: Bool
    let facts: SidebarTabFacts
    let pane: Bool
    let muted: Bool
    let nativeDragPreview: Bool
    /// Changes when a drag of this row ends, so the row is drawn anew. See `DragRelease`.
    let released: Int
    @State private var dragWidth = Look.sidebarWidth - Look.inset * 2
    @Environment(\.strip) private var strip
    @Environment(\.colorScheme) private var colorScheme

    @Environment(\.livePR) private var pr
    @State private var returnHovering = false
    /// One closure for the row's lifetime. A closure made in `body` is new every time, and
    /// a new action makes the whole surface under it look changed on every pass.
    @State private var click = TabRowClick()

    var body: some View {
        let returning = tab.kind == .pinned && !tab.atHome
        // Only the model objects: capturing this view would tie its state storage to itself.
        click.perform = { [store, tab] in Self.select(tab, in: store) }
        let title = facts.title
        return surface()
        .inStrip(tab.id, strip)
        .tabTooltip(title, enabled: !renaming, preview: tab, in: store)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { dragWidth = $0 }
        .onDrag {
            dragPayload(tab, in: store,
                        ghost: AnyView(surface(held: true).environmentObject(store)
                            .environment(\.colorScheme, colorScheme).environment(\.livePR, pr)),
                        ghostWidth: dragWidth)
        } preview: {
            if !nativeDragPreview || (ticked && selectionCount > 1) {
                surface(held: true)
                    .frame(width: dragWidth)
                    .environmentObject(store)
                    .environment(\.colorScheme, colorScheme)
                    .environment(\.livePR, pr)
            } else { Color.clear.frame(width: 1, height: 1) }
        }
        // Arc's double-click-to-rename. Simultaneous, so the row's own single tap still
        // selects the tab first — which is what Arc does too, and what makes the rename
        // apply to the tab you are looking at.
        .simultaneousGesture(TapGesture(count: 2).onEnded { store.renamingTab = tab.id })
        // Right-clicking one of several ticked rows is about all of them; anywhere else it
        // is about the one tab, exactly as before.
        .contextMenu { SidebarTabContextMenu(store: store, tab: tab) }
        // One element per tab, the way a tab in Safari reads: the title is the label, the
        // state is the value, and the close button becomes an action rather than a second
        // element the user has to find and then guess the meaning of.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected || ticked ? [.isButton, .isSelected] : .isButton)
        .accessibilityHint("Activate to show this tab. Rename and other commands are in Actions.")
        .accessibilityAction { store.selection.clear(); store.current = tab.id }
        // The same words the row's own glyph is showing — a pinned row's ⌘W unloads before
        // it unpins, and an action named "Close Tab" that does neither is a lie.
        .accessibilityAction(named: tab.kind == .today ? "Archive Tab" : closeVerb) {
            store.archive(tab.id)
        }
        .accessibilityAction(named: tab.kind == .pinned ? "Unpin Tab" : "Pin Tab") {
            store.togglePinned(tab.id)
        }
        // The row reads as one element, so the favicon's return arrow is an action on the
        // row rather than a second thing for VoiceOver to find — and only on a row that has
        // somewhere to go, because an action offered on every row that did nothing on most
        // of them is worse than no action at all. Same words as the glyph's own label.
        .accessibilityActions {
            if TabRowGlyph.showsGoHome(stays: tab.stays, atHome: tab.atHome, hovering: true) {
                Button(returning ? "Back to Pinned URL" : "Go back to pinned page") {
                    store.goHome(tab.id)
                }
                if returning {
                    Button("Separate From Pinned Tab") {
                        store.goHome(tab.id, separating: true)
                    }
                }
            }
        }
        .accessibilityAction(named: "Rename Tab") { store.renamingTab = tab.id }
        .accessibilityAction(named: "Duplicate Tab") { TabActions.duplicate(tab, in: store) }
        .accessibilityAction(named: "Favourite Tab") { store.move(tab.id, to: .favourite) }
        .accessibilityAction(named: "Close Other Tabs") { closeOthers() }
        .accessibilityAction(named: muted ? "Unmute Tab" : "Mute Tab") {
            TabAudio.toggleMute(tab)
        }
    }

    /// What `SidebarTabSurface` works out for itself, already worked out by the shell
    /// above: a second observer per row would hear every publication only to agree.
    private func surface(held: Bool = false) -> some View {
        SidebarTabPresentation(store: store, tab: tab, held: held,
                               returnHovering: held ? .constant(returnHovering) : $returnHovering,
                               pr: pr, action: click.action, selected: selected, ticked: ticked,
                               previewing: false, renaming: renamingThis, facts: facts)
    }
    /// What ⌘W will actually do to this row, in words. See `TabRowGlyph`.
    private var closeVerb: String {
        TabRowGlyph.decide(kind: tab.kind, suspended: tab.suspended,
                           pane: pane,
                           atHome: tab.atHome).verb
    }

    /// What a click on a row means, by what is held down: ⌘ ticks it into the selection, ⇧
    /// takes the run from the last row clicked, ⌥ opens it *beside* the one you are reading
    /// in a split, ⌥⌘ floats it off into a Little Arc leaving the row where it is, and a
    /// plain click drops the selection and shows the tab. `TabActions.rowClick` is the
    /// table, proved offline — one place the meaning of a click is decided.
    /// ponytail: `NSEvent.modifierFlags` read at the moment of the tap rather than a
    /// modifier-aware gesture. SwiftUI's tap carries no flags, and the only alternative is a
    /// second hit-testing layer over every row. Ceiling: it reads the *current* state of the
    /// keyboard, so a modifier released inside the same click's few milliseconds is missed.
    private static func select(_ tab: Tab, in store: TabStore) {
        let mods = NSEvent.modifierFlags
        switch TabActions.rowClick(option: mods.contains(.option),
                                   command: mods.contains(.command),
                                   shift: mods.contains(.shift),
                                   isCurrent: store.current == tab.id) {
        // Showing a tab is the one click that is about *this* row and no other, so it is
        // also what ends a selection.
        case .show:
            store.selection.clear()
            store.current = tab.id
        case .split:  store.addPane(tab.id)
        case .tick:   store.toggleSelection(tab.id)
        case .range:  store.extendSelection(to: tab.id)
        // A row with no page yet — a parked favourite that has never loaded — has nothing to
        // hand over, so it is shown instead of opening an empty window.
        case .little:
            // A Private Window's row must not float out into a window that keeps cookies
            // and writes history — the Little Arc inherits the window's privacy.
            if let url = tab.currentURL {
                LittleArc.open(url, isPrivate: store.isPrivate, profileID: store.profileID)
            } else {
                store.current = tab.id
            }
        }
    }

    private func closeOthers() {
        // Favourites and pinned tabs are not "other tabs" — they stay whatever happens.
        store.archiveToday(store.tabs.filter { $0.id != tab.id && $0.kind == .today }.map(\.id))
    }
}

/// Holds what a click on the row currently means behind a closure that never changes.
@MainActor private final class TabRowClick {
    var perform: () -> Void = {}
    private(set) lazy var action: () -> Void = { [weak self] in self?.perform() }
}

struct SidebarTabContextMenu: View {
    let store: TabStore
    let tab: Tab

    var body: some View {
        // A pane belongs to the split's one selected row. Its extension subject
        // remains the clicked pane, independently of that row's lead tab.
        let row = store.split(containing: tab.id).flatMap { store.leadPane($0) } ?? tab.id
        if store.selection.contains(row), store.selection.count > 1 {
            BulkMenu(store: store, count: store.selection.count, kind: store.selection.section ?? tab.kind)
            SidebarExtensionMenu(store: store, tab: tab)
        } else {
            TabMenu(store: store, tab: tab)
        }
    }
}

/// The right-click menu on any tab in the sidebar, in Arc's shape: what this tab is, where
/// it can go, and how to be rid of it. `Move To` names the other two sections, so a tab can
/// be moved without a drag — which is the only route VoiceOver and the keyboard have.
///
/// ponytail: `store` is passed in rather than read from the environment, as `SpaceMenu`
/// does — a context menu is hosted in its own window, and a missing `@EnvironmentObject`
/// there is a crash rather than a blank menu.
/// The names are Arc's, in the repo's spelling: Arc writes "Favorite", Vane writes
/// "Favourite" everywhere else and one menu is not the place to start spelling it two ways.
package struct TabMenu: View {
    let store: TabStore
    @ObservedObject var tab: Tab

    package var body: some View {
        if let pr = store.livePullRequest(tab.id) {
            LivePullRequestMenu(store: store, tab: tab, pr: pr)
        } else {
            ordinaryMenu
        }
        SidebarExtensionMenu(store: store, tab: tab)
    }

    @ViewBuilder private var ordinaryMenu: some View {
        Button("Copy Link") { copyLink() }
            .disabled(tab.currentURL == nil)
        // Arc's own two, in Arc's order. Rename is also a double-click on the row; Duplicate
        // has no gesture at all, which is exactly why it has to be here.
        ReopenMenu(store: store, tab: tab)
        if tab.kind == .today { BranchMenu(store: store, tab: tab) }
        Button("Rename…") { store.renamingTab = tab.id }
        if TabActions.rename(tab) != nil {
            Button("Use the Page’s Own Title") { TidyTitles.rename(tab, to: nil) }
        }
        RegenerateTitleItem(tab: tab)
        Button("Duplicate") { TabActions.duplicate(tab, in: store) }
            .disabled(tab.currentURL == nil)
        Button("Reload") { tab.reload() }
            .disabled(tab.currentURL == nil)
        Button(TabAudio.isMuted(tab) ? "Unmute" : "Mute") { TabAudio.toggleMute(tab) }
        Divider()
        SplitItems(store: store, tab: tab)
        Divider()
        switch tab.kind {
        case .favourite:
            Button("Unfavourite Tab") { store.toggleFavourite(tab.id) }
        case .pinned:
            if !tab.atHome, TabAddress.restorable(tab.currentURL) {
                Button("Replace Pinned URL with Current") { store.replacePinnedURL(tab.id) }
            }
            Button("Unpin Tab") { store.togglePinned(tab.id) }
        case .today:
            if !store.isPrivate { Button("Favourite Tab") { store.move(tab.id, to: .favourite) } }
            Button("Pin Tab") { store.togglePinned(tab.id) }
        }
        Menu("Move To") {
            ForEach(TabKind.allCases.filter { $0 != tab.kind && !(store.isPrivate && $0 == .favourite) }, id: \.self) { kind in
                Button(TabMenu.name(kind)) { store.move(tab.id, to: kind) }
            }
        }
        // Arc’s "New Folder" on a tab makes the folder *around* that tab. "Move to Folder"
        // is the same move without a drag, which is the only route the keyboard and
        // VoiceOver have. Both are about the tab's *own* section: a Today tab gets a Today
        // folder round it and stays in Today, a pinned one a pinned folder. A favourite has
        // no shape of its own — there is nowhere in a grid for a folder row — so it is
        // pinned on the way in, exactly as it always was.
        let shape = TabStore.shape(of: tab.kind) ?? \.pins
        Button("New Folder") { store.newFolder(from: tab.id, in: shape) }
        if store[keyPath: shape].filed.contains(tab.id.uuidString) {
            Button("Remove from Folder") { store.dropAtSectionRoot([tab.id], into: tab.kind) }
        }
        let folders = store.menuFolders(in: store[keyPath: shape])
        if !folders.isEmpty {
            Menu("Move to Folder") {
                ForEach(folders) { folder in
                    Button(folder.name) { store.move(tab.id, into: folder.id, in: shape) }
                }
            }
        }
        MoveToSpaceMenu(store: store, tab: tab)
        Divider()
        // A favourite or a pinned tab has no "archive": closing it parks it in place, which
        // is what the section means, so the item says what will actually happen — and on a
        // pinned row that is Unload first, Unpin after. See `TabRowGlyph`.
        Button(tab.kind == .today
               ? "Archive Tab"
               : TabRowGlyph.decide(kind: tab.kind, suspended: tab.suspended,
                                    pane: store.split(containing: tab.id) != nil,
                                    atHome: tab.atHome).verb) {
            store.archive(tab.id)
        }
        if tab.kind == .today {
            Button("Archive Tabs Below") { archiveBelow() }
        }
    }

    /// What a section is called in a menu. The sidebar's own headings are the same words.
    package static func name(_ kind: TabKind) -> String {
        switch kind {
        case .favourite: "Favourites"
        case .pinned:    "Pinned"
        case .today:     "Today"
        }
    }

    private func copyLink() {
        guard let u = tab.currentURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(u.absoluteString, forType: .string)
        axAnnounce("Link copied.")
    }

    /// Arc's "Archive Tabs Below": everything after this one in Today, and nothing above it.
    private func archiveBelow() {
        guard let i = store.tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let below = store.tabs[(i + 1)...].filter { $0.kind == .today }
        store.archiveToday(below.map(\.id))
        axAnnounce("Archived \(below.count) tab\(below.count == 1 ? "" : "s").")
    }
}

/// The compact menu for rows generated by a GitHub live folder.
private struct LivePullRequestMenu: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    let pr: GitHub.MenuPR

    var body: some View {
        Button("Copy Link") { copy(pr.url.absoluteString, announcement: "Link copied.") }
        Button(pr.issue ? "Copy Issue #" : "Copy PR #") {
            copy(String(pr.number), announcement: pr.issue ? "Issue number copied." : "PR number copied.")
        }
        ShareLink(item: pr.url) { Text("Share") }
        RegenerateTitleItem(tab: tab)
        Divider()
        Button("Open in Split View") {
            if store.current == nil { store.current = tab.id; store.addSplit() }
            else if store.current == tab.id { store.addSplit() }
            else { store.addPane(tab.id) }
        }
        .disabled(store.isLittle || (store.activeSplit?.isFull == true
                                    && store.activeSplit?.contains(tab.id) != true)
                  || (store.current == tab.id && store.activeSplit?.isFull == true))
        Divider()
        Button(pr.issue ? "Archive Issue" : "Archive Pull Request") { store.archivePullRequest(tab.id) }
    }

    private func copy(_ value: String, announcement: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        axAnnounce(announcement)
    }
}

private struct RegenerateTitleItem: View {
    @ObservedObject var tab: Tab
    @AppStorage("appleAI", store: .vane) private var aiEnabled = false
    @AppStorage("tidyTitles", store: .vane) private var titlesEnabled = true

    var body: some View {
        if aiEnabled && titlesEnabled && TidyTitles.canRegenerate(tab) {
            Button("Regenerate Title") { Task { await TidyHooks.regenerateTitle(tab) } }
        }
    }
}

/// The split-view corner of a tab's menu, in Arc's words: "Add Split View" when there is no
/// split to join, "Add to Split" when there is. Its own view because it is the one part of
/// the menu that has to ask the window what is split at the moment it opens.
private struct SplitItems: View {
    let store: TabStore
    @ObservedObject var tab: Tab

    var body: some View {
        if let split = store.split(containing: tab.id) {
            Button("Swap") { store.swapPanes(split) }
            Button("Separate All Tabs") { store.separateSplit(split) }
            RotateSplitButton(store: store, tab: split.activeTab)
            Button(Command.removeSplit.title) { store.archive(tab.id) }
        } else if let active = store.activeSplit {
            Button("Add to Split") { store.addPane(tab.id, beside: active.activeTab) }
                .disabled(active.isFull)
        } else {
            // On the tab you are already looking at there is nothing to split it *with*, so
            // this is the same thing ⌃⇧= does: a new pane, with the bar up over it.
            Button(Command.addSplit.title) {
                if store.current == tab.id { store.addSplit() } else { store.addPane(tab.id) }
            }
        }
    }
}

extension View {
    /// A row's trailing glyph, given something to aim at. The button *is* the square; the
    /// glyph is only what you can see of it — see `Look.rowTarget` for why a bare glyph is
    /// not a target on a row that answers a click of its own.
    fileprivate func rowTarget() -> some View {
        frame(width: Look.rowTarget, height: Look.rowTarget).contentShape(.rect)
    }
}

/// A tab title that says so when the on-device model has just renamed the row: the old name
/// fades out from underneath while the new one is wiped in from the left.
///
/// Only ever for a *model* answer — `Tab.titleReveal` is bumped by nothing else — because
/// the point is to explain a name that changed while nobody touched the tab. A page
/// navigating retitles the row silently, exactly as it always has.
///
/// The old name is drawn *behind* the new one rather than over it, so what shows through the
/// part the wipe has not reached yet is the name the row had a moment ago. That is the whole
/// trick, and it is why this is a mask rather than two crossfading labels.
///
/// `withAnimation`'s completion handler drops the old name and restores the plain label,
/// so nothing here has to be cancelled when
/// the row goes — and a row that has never been renamed runs no animation at all, because
/// `onChange` never fires.
private struct ShimmerTitle: View {
    let title: String
    let reveal: TitleReveal
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    /// How far the wipe has got, in fractions of the title's width. It rests one soft edge
    /// *past* the end so the mask is solid black at rest — the resting state of this view is
    /// a plain `Text` with nothing done to it.
    private static let full: CGFloat = 1 + Look.shimmerEdge
    @State private var wipe: CGFloat = ShimmerTitle.full
    /// The name being replaced, while it is still on its way out.
    @State private var leaving: String?
    @State private var leavingOpacity: Double = 0
    /// Whether a wipe is actually in flight. The mask and old title only exist during the
    /// rename; a row at rest is a plain `Text` with nothing done to it.
    ///
    /// Its own flag rather than a test on `wipe`: `withAnimation` sets the state to its
    /// final value at once and animates the *rendering*, so `wipe` is already at rest while
    /// the sweep is still on screen. The animation's completion handler is what knows.
    @State private var wiping = false
    @State private var generation = UUID()

    var body: some View {
        Group {
            if wiping || leaving != nil {
                Text(title)
                    .mask { wipeMask }
                    .background(alignment: .leading) { ghost }
            } else {
                Text(title)
            }
        }
        .onChange(of: reveal) { _, new in start(new) }
        .onChange(of: reduceMotion) { if reduceMotion { finish() } }
        .onChange(of: batterySaver.isActive) { if batterySaver.isActive { finish() } }
    }

    /// Opaque up to the wipe's edge, clear past it, with `shimmerEdge` of gradient between
    /// the two so the edge reads as light moving across the words rather than as a crop.
    private var wipeMask: some View {
        let lit = min(max(wipe - Look.shimmerEdge, 0), 1)
        let edge = min(max(wipe, 0), 1)
        return LinearGradient(stops: [.init(color: .black, location: 0),
                                      .init(color: .black, location: lit),
                                      .init(color: .clear, location: edge),
                                      .init(color: .clear, location: 1)],
                              startPoint: .leading, endPoint: .trailing)
    }

    /// The old name, showing through whatever the wipe has not covered yet. Bounded by the
    /// new title's width on purpose: a longer old name is truncated rather than allowed to
    /// draw out over the row's trailing glyphs for the fifth of a second it is alive.
    @ViewBuilder private var ghost: some View {
        if let leaving {
            Text(leaving)
                .lineLimit(1)
                .truncationMode(.tail)
                .opacity(leavingOpacity)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func start(_ reveal: TitleReveal) {
        guard reveal.count > 0 else { return }
        guard !reduceMotion && !batterySaver.isActive else { finish(); return }
        // A second rename changes the text under the existing wipe. Keep its current
        // presentation and completion rather than restarting the mask at the left edge.
        if wiping {
            leaving = reveal.from.isEmpty ? nil : reveal.from
            return
        }
        let token = UUID()
        generation = token
        leaving = reveal.from.isEmpty ? nil : reveal.from
        leavingOpacity = 1
        wiping = true
        wipe = 0
        withAnimation(Look.shimmerFade) { leavingOpacity = 0 } completion: {
            guard generation == token else { return }
            leaving = nil
        }
        // The sweep is the longer of the two, so its completion is where the row goes back
        // to being a plain label.
        withAnimation(Look.shimmerSweep) { wipe = ShimmerTitle.full } completion: {
            guard generation == token else { return }
            wiping = false
        }
    }

    private func finish() {
        generation = UUID()
        Motion.animate(Look.quick) {
            wipe = ShimmerTitle.full
            leaving = nil
            leavingOpacity = 0
            wiping = false
        }
    }
}

/// What a row's trailing glyph does, decided by which section the tab is in, whether it is a
/// pane of the split on screen, and whether it still holds a page. Arc's rule: the × on a
/// pinned row unloads the *page* first, and only a second press — on a row that now has
/// nothing to unload — takes the pin off and drops the tab into Today. Nothing here ever
/// deletes a pinned tab, and the press that takes the pin off says so with an Undo (see
/// `TabStore.unpin`), because a pinned tab comes up from disk parked and so meets that press
/// in its commonest state, on a glyph that looks like every other × in the app.
/// `TabStore.close` reads the same table, so ⌘W agrees with the glyph the row is showing.
///
/// A pane is asked about first, and a pane is never a two-step: a pinned tab shown as a pane
/// closes as a *pane*, because a pane is not a pin. Without that the split row's ×, its
/// "Close Pane" action, ⌃⇧− and Remove Split all unloaded or unpinned the pane and left it
/// on screen — a split there was no way out of.
///
/// Pure, and deliberately: it is a small table, it is what the tooltip, the symbol, the
/// VoiceOver label and `close` all read, and one of those drifting is exactly the bug this
/// replaces. `selfcheck --pure` drives every row of it with no window and no tab.
package enum TabRowGlyph: Equatable, Sendable, CaseIterable {
    /// The tab goes: Today's ×, a favourite's — which parks the tile at its home — and any
    /// pane's, which takes the pane out of the split.
    case close
    /// The page goes, the row stays exactly where it is. A loaded pinned tab.
    case unload
    /// The pin goes and the tab drops into Today. A pinned tab with no page left to unload.
    case unpin

    /// `suspended` means "has no live page". Read straight off `Tab.suspended` and nothing
    /// else: "or it has no url" looks like the same question and is not, because `resume`
    /// hands the web view a load and clears `parkedURL` before `WKWebView.url` has caught up
    /// with it — so a × pressed right after clicking a parked pinned row met a tab that was
    /// very much alive with no url to show, and unpinned it in one click.
    ///
    /// `pane` is "this row is one pane of the split on screen", which wins over everything:
    /// what a pane's × closes is the pane.
    ///
    /// `atHome` is "this row is on the page it was pinned at" (`Tab.atHome`). It is what
    /// makes the two-step a *three*-step, and only for a row that has wandered: page →
    /// home → unpin. A parked row sitting somewhere it was never pinned still has something
    /// to take away — the wander — so it answers `.unload`, which `TabStore.close` reads as
    /// "send it home"; only the press after that, on a row back on its own page, takes the
    /// pin off. Its glyph is the minus every unload draws, not the × that would promise to
    /// take the pin off. A row with no home to go back to — one pinned while it was still
    /// blank — is `atHome` by definition and is the two-step it always was.
    package static func decide(kind: TabKind, suspended: Bool, pane: Bool,
                       atHome: Bool = true) -> TabRowGlyph {
        guard !pane, kind == .pinned else { return .close }
        return suspended && atHome ? .unpin : .unload
    }

    /// Whether this close is a pane close. `inSplit` is what `splits` says right now;
    /// `forced` is a caller that knows better, and there is one — "Close Split View" takes a
    /// split down one tab at a time, and a split shrinks back to a plain tab at two panes, so
    /// by the time the last id is asked for, `splits` has already forgotten it was ever a
    /// pane. A pinned last pane read that as an ordinary pinned row and unloaded — or, if it
    /// was parked, unpinned itself with a toast — instead of leaving the split the way the
    /// two before it did. See `TabStore.closeSplit`.
    package static func isPane(inSplit: Bool, forced: Bool) -> Bool { inSplit || forced }

    /// The second half of the unload step. `suspend` parks a *page*, so it declines a tab
    /// whose web view has no url — and that is two different tabs wearing one face. A pinned
    /// row that has never been given a page has nothing to unload, and the press may as well
    /// be the step that takes the pin off; a row whose page is on its way in — the gap
    /// between `resume` handing the view a load and `WKWebView.url` catching up with it — has
    /// very much got one, and unpinning *that* loses a row the user had only just clicked
    /// awake to a press that asked to unload. `Tab.hasEverLoaded` tells the two apart.
    package static func unpinsWithNothingParked(hasEverLoaded: Bool) -> Bool { !hasEverLoaded }

    /// Whether a wandered favourite tile shows its corner button. The menu and
    /// accessibility actions offer going back either way.
    package static let favouriteGoHomeKey = "favouriteGoHomeButton"
    static var favouriteGoHomeShown: Bool { UserDefaults.vane.object(forKey: favouriteGoHomeKey) as? Bool ?? true }

    /// The other end of the row: whether the favicon is showing the return arrow instead.
    /// A row that stays, off the page it stands for, under the pointer — Arc's go-home, and
    /// the shortest way to the trip the × takes at its middle step. It lives here rather
    /// than in the view because it is the same question `decide` asks with `atHome`, and
    /// two places disagreeing about "has this row wandered" is a row offering to go home
    /// while its × says there is nowhere to go.
    package static func showsGoHome(stays: Bool, atHome: Bool, hovering: Bool) -> Bool {
        stays && !atHome && hovering
    }

    package var symbol: String {
        switch self {
        case .close, .unpin: "xmark"
        // Not "xmark": the × on a pinned row would be promising to close something, and a
        // minus is what every unload control in this app draws.
        case .unload: "minus"
        }
    }

    /// The tooltip and the menu wording, in Arc's words.
    package var verb: String {
        switch self {
        case .close:  "Close Tab"
        case .unload: "Unload Tab"
        case .unpin:  "Unpin Tab"
        }
    }

    /// What VoiceOver says, in front of the tab's name.
    package var spoken: String {
        switch self {
        case .close:  "Close "
        case .unload: "Unload "
        case .unpin:  "Unpin "
        }
    }
}

extension Tab {
    /// Recovery also parks a page, but requires an explicit recovery action.
    var sidebarSleeping: Bool { suspended && !needsRecovery && SidebarToolPreferences.sleeping }
    var sleepHint: String? { sidebarSleeping ? "Sleeping — saving memory and battery." : nil }
}

/// The speaker and the close button. Split out only because one expression with both of
/// them plus the row's own modifiers stopped type-checking in reasonable time.
///
/// ponytail: `store` is handed in rather than read from the environment. It used to be an
/// `@EnvironmentObject`, which made every trailing view in the sidebar a dependent of every
/// `@Published` on the store — so one `current` write invalidated two views per row instead
/// of one. Nothing here reads the store except the click.
private struct TabRowTrailing: View {
    @Environment(\.hiddenBranchTabs) private var hiddenTabs
    @Environment(\.spaceChromeTheme) private var chromeTheme
    @Environment(\.feel02PressFeedbackEnabled) private var interactiveSurface
    let store: TabStore
    @ObservedObject var tab: Tab
    /// On a split's row the × closes the pane the row is showing, not a whole tab's worth of
    /// row — so it says so, in the tooltip and to VoiceOver.
    var pane = false
    /// The tab the × closes. On a split's row the speaker follows whichever pane is making
    /// the noise, but the × — like ⌘W and the row's "Close Pane" action — closes the pane
    /// the row is showing, which may be a different one.
    var closes: Tab? = nil
    /// The tabs whose debugger sessions the row reports: every pane, on a split's row.
    var driven: [Tab.ID]? = nil
    @State private var closeHovering = false
    /// The hidden × is a button, a tooltip, a keyboard control and a hover tracker. Built in
    /// every row it cost a Space switch or a folder opening a fifth of its frames, for a
    /// glyph only the hovered row shows. It is built on hover and kept until it has faded.
    @State private var closeBuilt = false
    @Environment(\.rowHovering) private var hovering
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    private var reduced: Bool { reduceMotion || batterySaver.isActive }

    @ViewBuilder var body: some View {
        if interactiveSurface { controls }
        else {
            // Captured rows never hover: their zero-width close button has no ink.
            // Do not construct that button's focus/tooltip graph in every preview.
            HStack(spacing: 0) {
                debuggerGlyph
                if tab.audible || TabAudio.isMuted(tab) { audioGlyph }
                branchCount
                if tab.sidebarSleeping { moon }
            }
            .foregroundStyle(Look.inkSecondary)
        }
    }

    @ViewBuilder private var branchCount: some View {
        if hiddenTabs > 0 {
            Text(verbatim: String(hiddenTabs))
                .font(Look.caption.weight(.semibold)).monospacedDigit()
                .foregroundStyle(Look.inkTertiary)
                .fixedSize()
                .frame(minWidth: Look.rowTarget)
                .contentTransition(.numericText())
                .animation(reduced ? nil : Look.quick, value: hiddenTabs)
                .allowsHitTesting(false)
                .accessibilityHidden(true) // Announced by the disclosure.
        }
    }

    private var moon: some View {
        Image(systemName: "moon.fill")
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(Look.inkTertiary)
            .rowTarget()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private var debuggerGlyph: some View {
        ExtensionDebuggerRowGlyph(debugger: store.extensions.debugger, tabs: driven ?? [tab.id])
    }

    private var audioGlyph: some View {
        Image(systemName: TabAudio.isMuted(tab) ? "speaker.slash.fill" : "speaker.wave.2.fill")
            .contentTransition(reduced ? .identity : .symbolEffect(.replace))
            .animation(reduced ? nil : Look.quick, value: TabAudio.isMuted(tab))
            .font(Look.rowGlyph)
            .rowTarget()
    }

    @ViewBuilder private var controls: some View {
        let closing = closes ?? tab
        // No gap: each glyph now carries its own `Look.rowTarget` square, and two squares
        // side by side already leave the glyphs inside them a control's worth of air apart.
        // A gap on top of that would be a strip of bare row between two buttons, which
        // belongs to the row's own tap and so *shows* the tab from between its two glyphs.
        HStack(spacing: 0) {
            debuggerGlyph
            if tab.audible || TabAudio.isMuted(tab) {
                Button { TabAudio.toggleMute(tab) } label: {
                    audioGlyph
                }
                .nativeSidebarKeyboardControl()
                .vaneTooltip(TabAudio.isMuted(tab) ? "Unmute Tab" : "Mute Tab")
                .accessibilityLabel(TabAudio.isMuted(tab) ? "Unmute \(tab.title)" : "Mute \(tab.title)")
            }
            branchCount
            // On a split's row the glyph is about the *pane*, which is closed whatever
            // section its tab is in — a pane is not a pin. The table knows that; it is
            // an input to it rather than a special case around it, so `TabStore.close`
            // reaches the same answer for the same row.
            // The sleeping badge shares the close slot so hovering doesn't shift the title.
            ZStack(alignment: .trailing) {
                if tab.sidebarSleeping && !hovering { moon.transition(.opacity) }
                if hovering || closeBuilt {
                    closeButton(closing)
                        .opacity(hovering ? 1 : 0)
                        .task(id: hovering) {
                            guard !hovering, (try? await Task.sleep(for: .seconds(1))) != nil, !hovering else { return }
                            closeBuilt = false
                        }
                }
            }
            .frame(width: hovering || tab.sidebarSleeping ? Look.rowTarget : 0,
                   height: Look.rowTarget, alignment: .trailing)
            .clipped()
            .animation(reduced ? nil : Look.quick, value: tab.sidebarSleeping)
            .onChange(of: hovering) { _, inside in
                if inside { closeBuilt = true } else { closeHovering = false }
            }
        }
        .buttonStyle(TactileButtonStyle())
        .foregroundStyle(Look.inkSecondary)
    }

    private func closeButton(_ closing: Tab) -> some View {
        let glyph = TabRowGlyph.decide(kind: closing.kind, suspended: closing.suspended,
                                       pane: pane, atHome: closing.atHome)
        return Button { store.close(closing.id) } label: {
                SpaceIcon(glyph.symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .rowTarget()
                    .background {
                        RoundedRectangle(cornerRadius: Look.cardRadius, style: .continuous)
                            .fill(closeHovering ? chromeTheme.controlFill : .clear)
                            .animation(reduced ? nil : Look.quick, value: closeHovering)
                    }
            }
            .onHover { closeHovering = $0 }
            .onDisappear { closeHovering = false }
            .nativeSidebarKeyboardControl()
            .vaneTooltip(pane ? "Close Pane" : glyph.verb, shortcut: "⌘W")
            .accessibilityLabel((pane ? "Close pane " : glyph.spoken)
                                + TidyTitles.title(for: closing))
            // A pinned row's glyph changes under the pointer the moment its page is
            // unloaded, so the swap is the same fade the rest of the row uses rather
            // than a cut from − to ×.
            .contentTransition(reduced ? .identity : .symbolEffect(.replace))
            // Hidden controls never take input or keyboard focus.
            .allowsHitTesting(hovering)
            .disabled(!hovering)
            .accessibilityHidden(!hovering)
            // Visibility is driven by the opacity in the shared slot.
            .transition(.identity)
    }
}

/// A wandered pin reveals its Return tile and caption while the tile itself is hovered.
/// Favourites keep their compact return arrow under the pointer. Rows at home and Today
/// keep their ordinary favicon.
/// See `TabRowGlyph.showsGoHome`, where that is decided.
private struct TabHomeIcon: View {
    let store: TabStore
    @ObservedObject var tab: Tab
    @Binding var returnHovering: Bool
    var rowSelected = false
    var separating = false
    var size: CGFloat = Look.rowIcon
    @Environment(\.rowHovering) private var hovering
    @Environment(\.ghostTileMorph) private var morph

    var body: some View {
        if morph != nil && tab.kind == .favourite {
            // The favourite's artwork remains the same icon through both directions;
            // its return control belongs in the tile corner, not in the icon's place.
            TabIcon(tab: tab, size: size)
        } else if tab.kind == .pinned && !tab.atHome {
            GoHomeGlyph(store: store, tab: tab, tiled: true, returnHovering: $returnHovering,
                        rowSelected: rowSelected, separating: separating)
                // Keep favicon and slash inside one return target. Hovering the
                // marker must reveal the caption without shifting the title.
                .frame(width: size, height: size)
                .frame(width: size + Look.returnMarkerGap + Look.returnMarkerWidth, height: size,
                       alignment: .leading)
        } else if TabRowGlyph.showsGoHome(stays: tab.stays, atHome: tab.atHome, hovering: hovering) {
            // The favicon's box, so the row's text starts exactly where it always did. The
            // glyph's hit target is bigger than this and is allowed to spill past it — a
            // frame is a layout box, not a clip — which is what `rowTarget` is for.
            GoHomeGlyph(store: store, tab: tab).frame(width: size, height: size)
        } else {
            TabIcon(tab: tab, size: size,
                    faviconScale: tab.kind == .pinned ? 1 : Look.sidebarFaviconScale)
        }
    }
}

/// The return arrow itself. Its own view because a favourite draws it in the corner of its
/// tile rather than in the icon's place, and because the two must say the same words: the
/// tooltip, the VoiceOver label and the row's own accessibility action are all these.
private struct GoHomeGlyph: View {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.rowHovering) private var rowHovering
    @Environment(\.spaceChromeTheme) private var chromeTheme
    let store: TabStore
    let tab: Tab
    var tiled = false
    /// A favourite tile's corner badge: a small disc, not a row-sized target.
    var badge = false
    var returnHovering: Binding<Bool> = .constant(false)
    var rowSelected = false
    var separating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared

    var body: some View {
        Button {
            store.goHome(tab.id, separating: tiled && NSEvent.modifierFlags.contains(.command))
        } label: {
            if tiled {
                TabIcon(tab: tab, size: Look.rowIcon, faviconScale: 1)
                    .frame(width: Look.returnTileSize, height: Look.returnTileSize)
                    .overlay(alignment: .trailing) {
                    Text("/")
                        .font(.system(size: Look.rowIcon))
                        .foregroundStyle(Look.inkTertiary)
                        .fixedSize()
                        .frame(width: Look.returnMarkerWidth)
                        .padding(.trailing, 2)
                        .offset(y: -1)
                        // Only an inactive row's inset hover highlight hides the marker.
                        .opacity((rowHovering && !rowSelected) || returnHovering.wrappedValue ? 0 : 1)
                        .accessibilityHidden(true)
                    }
                .background(returnHovering.wrappedValue ? chromeTheme.hovered : .clear,
                            in: UnevenRoundedRectangle(topLeadingRadius: Look.pillRadius,
                                bottomLeadingRadius: Look.pillRadius,
                                bottomTrailingRadius: rowSelected ? 0 : Look.pillRadius,
                                topTrailingRadius: rowSelected ? 0 : Look.pillRadius))
                .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick,
                           value: returnHovering.wrappedValue)
                .contentShape(.rect(cornerRadius: Look.pillRadius))
                .searchGatedHover(returnHovering, enabled: isEnabled)
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { returnHovering.wrappedValue = false }
                }
                .onDisappear { returnHovering.wrappedValue = false }
            } else if badge {
                Image(systemName: "arrow.uturn.backward")
                    .font(.system(size: Look.goHomeBadgeGlyph, weight: .semibold))
                    .foregroundStyle(Look.inkSecondary)
                    .frame(width: Look.goHomeBadge, height: Look.goHomeBadge)
                    .background(.regularMaterial, in: .circle)
                    .overlay { Circle().strokeBorder(Look.inkQuiet, lineWidth: 0.5) }
                    .contentShape(.circle)
            } else {
                Image(systemName: "arrow.uturn.backward")
                    .font(Look.rowGlyph)
                    .foregroundStyle(Look.inkSecondary)
                    .rowTarget()
            }
        }
        .nativeSidebarKeyboardControl()
        .buttonStyle(TactileButtonStyle())
        .vaneTooltip(actionLabel)
        .accessibilityLabel(actionLabel)
    }

    private var actionLabel: String {
        tiled ? (separating ? "Separate From Pinned Tab" : "Back to Pinned URL") : "Go back to pinned page"
    }
}

/// A quiet, rounded square holding a favicon's place until it arrives.
private struct FaviconPlaceholder: View {
    let size: CGFloat

    var body: some View {
        RoundedRectangle(cornerRadius: size / 4, style: .continuous)
            .fill(Look.inkQuiet)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Observe only this host's arrivals at the icon leaf. A nil or unsupported URL
/// has no subscription; profile caches never share their observers.
struct CachedFavicon<Content: View>: View {
    let cache: Favicons
    let url: URL?
    @ViewBuilder let content: (NSImage?) -> Content

    @ViewBuilder var body: some View {
        if let url, let key = Favicons.key(for: url) {
            HostCachedFavicon(cache: cache, url: url, key: key, content: content)
        } else {
            content(nil)
        }
    }
}

private struct HostCachedFavicon<Content: View>: View {
    let cache: Favicons
    let url: URL
    let content: (NSImage?) -> Content
    @ObservedObject private var arrival: FaviconHostArrival

    init(cache: Favicons, url: URL, key: String, content: @escaping (NSImage?) -> Content) {
        self.cache = cache
        self.url = url
        self.content = content
        // ObservedObject follows URL/profile changes in reused slots. StateObject
        // would retain the subscription selected by the slot's first initialization.
        arrival = cache.observation(for: key)
    }

    var body: some View { content(cache.icon(for: url)) }
}

/// A site's own icon, with a placeholder until it arrives (or forever, for a page that
/// has none). Callers can supply a symbol when the slot also identifies a specific feature.
package struct SiteIcon: View {
    let icon: NSImage?
    var fallback: String? = nil
    var size: CGFloat = 16
    var rounded = true

    package init(icon: NSImage?, fallback: String? = nil, size: CGFloat = 16, rounded: Bool = true) {
        self.icon = icon; self.fallback = fallback; self.size = size; self.rounded = rounded
    }

    package var body: some View {
        Group {
            if let icon {
                Image(nsImage: icon).resizable().interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: rounded && !icon.isTemplate
                        && SiteIconArtwork.hasOpaqueBackground(icon) ? size / 2 : 0))
            } else if let fallback {
                Image(systemName: fallback).resizable().foregroundStyle(.tertiary)
            } else {
                FaviconPlaceholder(size: size)
            }
        }
        .aspectRatio(contentMode: .fit)
        .frame(width: size, height: size)
    }
}

/// The icon rule shared by live tabs and previews restored from saved metadata.
struct SidebarPageIcon: View {
    let icon: NSImage?
    var easel = false
    var pr: GitHub.Row? = nil
    var rounded = true
    var size: CGFloat = Look.rowIcon
    var faviconScale: CGFloat = Look.sidebarFaviconScale

    private var hasMark: Bool { pr?.checks != nil || pr?.state == .merged || pr?.state == .closed }

    var body: some View {
        Group {
            if let pr, !pr.feed { GitHubMark().fill(Look.inkPrimary) }
            else if easel { EaselIcon().frame(width: 16, height: 16) }
            else if let icon {
                SiteIcon(icon: icon,
                         size: rounded ? size * faviconScale : size,
                         rounded: rounded)
            }
            else { FaviconPlaceholder(size: size) }
        }
        .frame(width: size, height: size)
        // The mark is cut out of the glyph under it, so it reads on any sidebar colour
        // instead of getting lost in the octocat.
        .mask {
            if hasMark {
                Rectangle().overlay(alignment: .bottomTrailing) {
                    Circle().frame(width: size * 0.68, height: size * 0.68)
                        .offset(x: size * 0.2, y: size * 0.2).blendMode(.destinationOut)
                }
                .compositingGroup()
            } else { Rectangle() }
        }
        .overlay(alignment: .bottomTrailing) {
            // GitHub's own marks, from the API rather than a page load. Merged and closed
            // (a row saying goodbye) outrank checks; then a dot while running, a tick when
            // passed, a cross when failed.
            Group {
                if pr?.state == .merged {
                    MergedMark().stroke(GitHub.Checks.merged, style: StrokeStyle(lineWidth: size * 0.075, lineCap: .round))
                } else if pr?.state == .closed {
                    ClosedMark().stroke(GitHub.Checks.failing.colour, style: StrokeStyle(lineWidth: size * 0.075, lineCap: .round))
                } else if let checks = pr?.checks {
                    if checks == .pending { Circle().fill(checks.colour).frame(width: size * 0.38, height: size * 0.38) }
                    else {
                        Image(systemName: checks == .passing ? "checkmark" : "xmark")
                            .font(.system(size: size * 0.47, weight: .heavy))
                            .foregroundStyle(checks.colour)
                    }
                }
            }
            .frame(width: size * 0.52, height: size * 0.52)
            .offset(x: size * 0.12, y: size * 0.12)
        }
        .accessibilityHidden(true)
    }
}

extension GitHub.Checks {
    /// GitHub's merged purple.
    static let merged = Color(red: 0.54, green: 0.34, blue: 0.90)

    var colour: Color {
        switch self {
        case .pending: Color(red: 0.86, green: 0.67, blue: 0.04)
        case .passing: Color(red: 0.25, green: 0.73, blue: 0.31)
        case .failing: Color(red: 0.97, green: 0.32, blue: 0.29)
        }
    }
}

/// The same, for a tab — separate only because it has to observe the tab to redraw when the
/// favicon lands, and because what it draws while none has is the whole of the rule below.
///
/// **Never a spinner.** This slot used to spin while `tab.loading`, and a row that turns
/// into a spinning wheel on every reload is a row you cannot point at: the mark you aim for
/// is gone for exactly as long as the page takes. Arc keeps the icon the tab had until the
/// next one has actually been decoded and then swaps it — which is free here, because
/// `Favicons.load` only ever writes on `didFinish`, so a tab holds its old icon for the
/// whole of a navigation. A tab that has never had one shows a quiet rounded square.
///
/// Loading is still said, twice: the pill's 2pt progress line, and the row's accessibility
/// value, which reads "loading" in words. In words and in a line, not in motion.
struct TabIcon: View {
    @ObservedObject var tab: Tab
    var size: CGFloat = 16
    var faviconScale: CGFloat = Look.sidebarFaviconScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var batterySaver = BatterySaver.shared
    /// Set only on the rows a live folder owns — see `PinnedRow`. Every other row in the app
    /// gets nil, which is the branch below doing nothing.
    @Environment(\.livePR) private var pr

    var body: some View {
        SidebarPageIcon(icon: tab.favicon, easel: tab.easelID != nil, pr: pr,
                        rounded: tab.currentURL?.isFileURL != true, size: size, faviconScale: faviconScale)
        .overlay(alignment: .bottomTrailing) {
            if tab.needsRecovery {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: max(9, size * 0.6)))
                    .symbolRenderingMode(.palette).foregroundStyle(.white, .orange)
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion || batterySaver.isActive ? nil : Look.quick, value: tab.needsRecovery)
        // Background artwork refreshes must not crossfade every sibling on this host.
        // Even identical images dip in opacity while SwiftUI blends their replacements.
        .animation(nil, value: tab.favicon)
        .accessibilityHidden(true)          // the row's own label and value say all of this
    }
}

// MARK: - Overlays

/// Arc's Library, at the bottom-left corner of the sidebar: the button that slides the
/// Library panel out over the sidebar. The panel itself is LibraryWindow.swift.
struct LibraryButton: View {
    @Environment(\.spaceChromeTheme) private var chromeTheme
    /// Only acted on: what the glyph draws is the Library's, never the store's.
    let store: TabStore
    /// Archive stays scoped to this window's profile; regular downloads span profiles.
    @ObservedObject var archive: Archive
    @ObservedObject var downloads: DownloadLibrary
    @ObservedObject var hover: DownloadsHover
    let hasPreviewItems: Bool
    let preparePreview: () -> Bool
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var filled: Bool { !archive.entries.isEmpty || !downloads.items.isEmpty || hasPreviewItems }
    private var hoverActive: Bool { hovered || hover.isVisible }

    private var control: some View {
        // Never disabled any more: the panel has this profile's Spaces and its history in
        // it as well as the two lists, so there is always something behind the glyph.
        Button {
            hover.dismiss()
            Library.toggle(Library.shared.section, in: store)
        } label: {
            LibraryDownloadGlyph(filled: filled, hovered: hoverActive)
                // The bucket's artwork occupies the bottom of its 24pt canvas.
                .offset(y: -4)
                .frame(width: Look.footerControl, height: Look.footerControl)
                .background(hoverActive ? chromeTheme.hovered : .clear,
                            in: Look.mac ? AnyShape(.circle) : AnyShape(.rect(cornerRadius: 8)))
                .contentShape(.rect)
        }
            // A ring around the glyph while anything is downloading, so progress is visible
            // without opening the Library to look for it.
            .overlay { DownloadRing(downloads: downloads) }
            .buttonStyle(TactileButtonStyle())
            .chromeGlass(.circle)
    }

    var body: some View {
        control
            // Always the footer's own ink: the Library stands where this whole row is, so
            // there is no state in which the glyph is on screen *and* the Library is open.
            .foregroundStyle(Look.inkSecondary)
            .onHover {
                hovered = $0
                hover.setHovered($0 && preparePreview(), over: .button)
            }
            .animation(reduceMotion ? nil : Look.quick, value: hoverActive)
            .onChange(of: downloads.items.map(\.id)) { refreshPreview(for: [.downloads, .media]) }
            .onChange(of: downloads.items.filter { $0.status == .done }.map(\.id)) {
                refreshPreview(for: [.media])
            }
            .onChange(of: archive.entries) { refreshPreview(for: [.archived]) }
            .accessibilityLabel("Library")
            .accessibilityValue("\(archive.entries.count) archived, \(downloads.items.count) download\(downloads.items.count == 1 ? "" : "s")")
            .accessibilityHint("Click to open Library. Hover to preview up to four items from the section selected in Previews Settings.")
    }

    private func refreshPreview(for categories: Set<LibraryHoverCategory>) {
        let category = LibraryHoverCategory.resolve(UserDefaults.vane.string(forKey: LibraryHoverCategory.key) ?? "downloads")
        guard categories.contains(category) else { return }
        if !preparePreview() { hover.dismiss() }
    }
}

/// Whether the pointer is over this window's sidebar. Observable, so only views that read
/// `inside` re-render when it flips.
@Observable package final class SidebarPointer { var inside = false }

/// Hover for the whole sidebar, by geometry alone. SwiftUI's `onHover` re-hit-tests as the
/// views under a still pointer change, so landing a Space switch reported a false exit and
/// Clear faded out and back. A tracking area only fires when the pointer actually crosses.
private struct SidebarPointerTracker: NSViewRepresentable {
    let pointer: SidebarPointer

    func makeNSView(context: Context) -> TrackerView { TrackerView(pointer: pointer) }
    func updateNSView(_ view: TrackerView, context: Context) {
        guard view.pointer !== pointer else { return }
        view.pointer = pointer
        view.sync()
    }

    final class TrackerView: NSView {
        var pointer: SidebarPointer

        init(pointer: SidebarPointer) {
            self.pointer = pointer
            super.init(frame: .zero)
            addTrackingArea(NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect, .enabledDuringMouseDrag], owner: self))
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func mouseEntered(with event: NSEvent) { set(true) }
        override func mouseExited(with event: NSEvent) { set(false) }
        /// A tracking area says nothing about a pointer that was already inside when it
        /// arrived, so read the pointer once the view has a frame. A sidebar leaving its window
        /// (a profile's store swapped out) says nothing about the pointer either.
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            sync()
        }

        func sync() {
            guard let window, !visibleRect.isEmpty else { return }
            set(visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
        }

        /// The window's own too: a new window's sidebar draws before the store is given the
        /// window, so it can be bound to the store's stand-in while previews read the window's.
        private func set(_ on: Bool) {
            pointer.inside = on
            if let shared = (window as? VaneWindow)?.sidebarPointer, shared !== pointer { shared.inside = on }
        }
    }
}

extension EnvironmentValues {
    @Entry var sidebarPointer: SidebarPointer? = nil
}
