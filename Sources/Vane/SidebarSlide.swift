import Observation
import SwiftUI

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
    /// widest edge, cut at the card's trailing edge, until the slide lands.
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

    final class Coordinator {
        var last: (shown: Bool, peeking: Bool)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let now = (shown: shown, peeking: peeking)
        defer { context.coordinator.last = now }
        guard let last = context.coordinator.last, last != now else { return }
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
        let pageDelta = ((width - TabStrip.hiddenGap(store)) * scale).rounded() / scale
        let started = store.librarySwipeMonitor.slide.slideSidebar(slide,
            distance: width + 2 * Look.floatingSidebarGap, pageDelta: pageDelta) { [weak store] in
            store?.sidebarSlideState.land()
        }
        if !started { state.land() }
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
