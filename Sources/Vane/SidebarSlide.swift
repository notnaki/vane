import Observation
import SwiftUI
import WebKit

/// A sidebar show/hide (⌘S) or edge peek that plays on the render server.
///
/// Interpolated by SwiftUI, every frame of these slides moved each native row view and
/// re-laid out the window (13–40 ms a frame), so a 120 Hz display dropped about half of
/// them. Instead SwiftUI lays out the destination once, unanimated, and
/// `LibrarySlideAnimator.slideSidebar` moves the surfaces' layers back from where they
/// were with additive Core Animation (the same FLIP as the Library slide).
enum SidebarServerSlide: Equatable {
    /// The docked sidebar, pushing the page card with it.
    case docked(shown: Bool)
    /// The floating sidebar, over the page.
    case peek(shown: Bool)

    var shown: Bool {
        switch self { case .docked(let shown), .peek(let shown): shown }
    }

    /// The SwiftUI animation each slide replaces (`Look.sidebarAnimation`,
    /// `Look.floatingSidebarAnimation`), as render-server timing.
    var timing: LayerSlide.Timing {
        switch self {
        case .docked: .easeOut(UIAnimation.sidebar.duration(0.2))
        case .peek: .spring(duration: UIAnimation.sidebar.duration(0.18), bounce: 0.08)
        }
    }
}

private struct SidebarServerSlideKey: TransactionKey {
    static let defaultValue: SidebarServerSlide? = nil
}

extension Transaction {
    /// Set on the window's update that publishes a render-server sidebar slide.
    var sidebarServerSlide: SidebarServerSlide? {
        get { self[SidebarServerSlideKey.self] }
        set { self[SidebarServerSlideKey.self] = newValue }
    }
}

/// What the sidebar surface needs while a slide plays on its layers.
@MainActor @Observable final class SidebarSlideState {
    /// Sliding out: keep the sidebar drawn at its destination (offscreen) until the
    /// render server has moved it there, rather than hiding it at the first frame.
    var holdingOut = false
    /// A docked show/hide is moving the page card: it keeps the page laid out at its
    /// widest edge, cut at the card's trailing edge, until the slide lands. An opening
    /// narrows the web view inside it with the card (`SidebarOpeningPage`).
    var dockedSliding = false
    /// Sliding in: the sidebar is inert until it lands. Its rows' enabled state flips
    /// once the motion is over, not in the update that starts it: `.disabled` walks
    /// every row, tens of milliseconds that otherwise hold the slide's first frame.
    var slidingIn = false

    func land() {
        if holdingOut { holdingOut = false }
        if dockedSliding { dockedSliding = false }
        if slidingIn { slidingIn = false }
    }
}

/// Starts the render-server slide on the window's update that publishes one.
struct SidebarSlideDriver: NSViewRepresentable {
    let store: TabStore
    let shown: Bool
    let peeking: Bool

    @MainActor final class Coordinator {
        var last: (shown: Bool, peeking: Bool)?
        let page = SidebarOpeningPage()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let now = (shown: shown, peeking: peeking)
        defer { context.coordinator.last = now }
        guard let last = context.coordinator.last, last != now else { return }
        // Whatever comes next lays the page out itself.
        context.coordinator.page.stop()
        // Hidden, the rows are not disabled (`LibrarySidebarCover`), and a row that has
        // the keyboard would keep it offscreen: a rename field still typing, say. Take it
        // out of them, as an opening Library does.
        if !shown, !peeking, let window = view.window {
            DispatchQueue.main.async { Self.releaseRowFocus(in: window) }
        }
        let state = store.sidebarSlideState
        guard let slide = context.transaction.sidebarServerSlide, store.profileVisible else {
            state.land()
            return
        }
        let width = SidebarWidth.inWindow(store)
        let scale = view.window?.backingScaleFactor ?? 2
        let pageDelta = ((width - BrowserPageFrame.gap) * scale).rounded() / scale
        let page = context.coordinator.page
        let started = store.librarySwipeMonitor.slide.slideSidebar(slide,
            distance: width + 2 * Look.floatingSidebarGap, pageDelta: pageDelta) { [weak store, weak page] in
            page?.land()
            store?.sidebarSlideState.land()
        }
        if !started { state.land() }
        else if slide == .docked(shown: true) { page.start(in: view, narrowing: pageDelta, over: slide.timing.duration) }
    }

    private static func releaseRowFocus(in window: NSWindow) {
        guard LibrarySidebarCover.hidesSidebar(in: window), let responder = window.firstResponder,
              let view = ((responder as? NSTextView)?.delegate as? NSView) ?? (responder as? NSView)
        else { return }
        // A row's own key view, or a field drawn in the sidebar (a Space's name, say): the
        // hidden sidebar is not disabled, so nothing there may keep typing offscreen.
        // Hidden, the sidebar is laid out wholly left of the window (the render server
        // slides its layers there); a page's own fields, native or web, are not.
        let field = view is NSTextField || responder is NSTextView
        guard NativeSidebarNavigation.owns(view) || field && view.convert(view.bounds, to: nil).maxX <= 0
        else { return }
        window.makeFirstResponder(nil)
    }
}

extension View {
    /// Swaps the window's own SwiftUI sidebar animations for a render-server slide on the
    /// update that publishes one (`TabStore.sidebarServerSlide`). Inside those animations.
    func sidebarServerSlide(_ store: TabStore) -> some View {
        transaction { transaction in
            guard let slide = store.sidebarServerSlide, !transaction.disablesAnimations else { return }
            transaction.animation = nil
            transaction.sidebarServerSlide = slide
        }
    }
}

/// A docked sidebar opening narrows the page with the card's visible edge, frame by frame.
///
/// The page keeps its widest layout until the slide lands (`dockedSliding`), so neither
/// SwiftUI nor the window lays out mid slide; held there, the page kept its wide layout,
/// cut at the card, and reflowed only at landing. Instead only the web view's own width
/// follows the card on the display link, on the render server's curve: one native frame
/// change per frame, which WebKit coalesces into its next geometry update, instead of a
/// window layout (about 20 ms) per frame. The host keeps its frame; at landing SwiftUI
/// sizes it to the width the page already has, and the page is handed back to it.
/// Closing needs none of this: its wider paint is prepared before it moves.
@MainActor final class SidebarOpeningPage: NSObject {
    private var link: CADisplayLink?
    private weak var view: NSView?
    private weak var host: WebHost?
    private var wide: CGFloat = 0
    private var delta: CGFloat = 0
    /// When the card started moving, or a little after: a page narrowing ahead of the card
    /// would bare the host's ground at the card's edge, one lagging is only cut there.
    private var began: CFTimeInterval?
    private var duration: TimeInterval = 0
    private var generation = 0
    /// `LayerSlide.Timing.easeOut`'s curve, which moves the card.
    private static let curve: UnitCurve = {
        let function = CAMediaTimingFunction(name: .easeOut)
        var first: [Float] = [0, 0], second: [Float] = [0, 0]
        function.getControlPoint(at: 1, values: &first)
        function.getControlPoint(at: 2, values: &second)
        return .bezier(startControlPoint: UnitPoint(x: Double(first[0]), y: Double(first[1])),
                       endControlPoint: UnitPoint(x: Double(second[0]), y: Double(second[1])))
    }()

    /// The card's model is already at its destination; the render server moves it back
    /// `delta` points and returns it over `duration`, starting at this turn's commit.
    func start(in view: NSView, narrowing delta: CGFloat, over duration: TimeInterval) {
        stop()
        guard delta > 0, duration > 0 else { return }
        // Found now, before SwiftUI lays out this update: `wide` is the pre-slide width,
        // so a layout that narrows the host anyway (not held by `dockedSliding`) stops it.
        // One page filling its host; a split's panes would part, so they keep the wide
        // layout until landing as before.
        guard let host = Self.onlyPage(in: view.window?.contentView), let web = host.web else { return }
        self.view = view
        self.host = host
        self.delta = delta
        self.duration = duration
        wide = host.bounds.width
        began = nil
        PageResizeStyle.prepare(web, nextSize: NSSize(width: wide - delta, height: web.frame.height))
        let generation = generation
        // The next turn runs after this one's commit, which starts the card's clock.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == generation else { return }
            self.began = CACurrentMediaTime()
        }
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    /// The slide landed: the page takes its final width now, and goes back to the host
    /// as SwiftUI resizes it, or shortly after should no resize come.
    func land() {
        link?.invalidate()
        link = nil
        // A host resized since the last frame owns the page already.
        guard let host, host.bounds.width == wide else { stop(); return }
        host.slidePage(toWidth: wide - delta)
        let generation = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.generation == generation else { return }
            self.stop()
        }
    }

    func stop() {
        generation &+= 1
        link?.invalidate()
        link = nil
        host?.endPageSlide()
        host = nil
    }

    @objc private func frame(_ link: CADisplayLink) {
        guard let window = view?.window else { stop(); return }
        guard let began else { return }
        // A tab switch or a window resize took the page or the host over.
        guard let host, let web = host.web, host.window === window, host.bounds.width == wide,
              web.frame.width <= wide else { stop(); return }
        let progress = min(1, max(0, (link.targetTimestamp - began) / duration))
        let scale = window.backingScaleFactor
        let width = ((wide - delta * Self.curve.value(at: progress)) * scale).rounded(.up) / scale
        host.slidePage(toWidth: width)
        if progress >= 1 { link.invalidate(); self.link = nil }
    }

    private static func onlyPage(in root: NSView?) -> WebHost? {
        var found: [WebHost] = []
        func visit(_ view: NSView) {
            guard found.count < 2, !view.isHidden else { return }
            if let host = view as? WebHost {
                if !host.offscreen { found.append(host) }
                return
            }
            view.subviews.forEach(visit)
        }
        root.map(visit)
        guard found.count == 1, let host = found.first, let web = host.web, web.superview === host,
              !web.isHidden, web.frame == host.bounds, web.autoresizingMask.contains(.width),
              host.resizeFraction.width == 1,
              host.subviews.allSatisfy({ $0 === web || !($0 is WKWebView) || $0.isHidden })
        else { return nil }
        return host
    }
}
