import AppKit
import Combine
import SwiftUI

extension Look {
    static let librarySlideDuration: TimeInterval = 0.24
    static let librarySlide = Animation.easeInOut(duration: librarySlideDuration)
}

/// Finger samples affect navigation geometry, not the browser or its tab rows.
@MainActor final class LibraryGesture: ObservableObject {
    @Published var progress: CGFloat? {
        didSet {
            if progress == nil { pageLeadingInset = nil }
        }
    }
    /// Capture the initial gutter; floating navigation interpolates it to its endpoint.
    @Published var pageLeadingInset: CGFloat?
    weak var paint: LibraryNavigationPaint?
}

private struct LibraryPageLeadingInset: EnvironmentKey {
    static let defaultValue: CGFloat? = nil
}

extension EnvironmentValues {
    var libraryPageLeadingInset: CGFloat? {
        get { self[LibraryPageLeadingInset.self] }
        set { self[LibraryPageLeadingInset.self] = newValue }
    }
}

/// Keep the animated geometry in one small observation boundary. The page, sidebar
/// and Library values remain unchanged during dragging, so their bodies can stay cached.
struct LibraryNavigationLayout<Page: View, Sidebar: View, Panel: View>: View {
    @ObservedObject var gesture: LibraryGesture
    let libraryOpen: Bool
    let sidebarShown: Bool
    let floating: Bool
    /// A docked sidebar show/hide playing on the render server. Read here, not in the
    /// window's body: its flip as a slide lands would otherwise re-run the whole window.
    let slideState: SidebarSlideState
    let pageGap: CGFloat
    @WindowSidebarWidth private var sidebarWidth
    let panelWidth: CGFloat
    let palettePresented: Bool
    let monitor: LibrarySwipeMonitor
    let page: Page
    let sidebar: Sidebar
    let panel: Panel

    private var progress: CGFloat { gesture.progress ?? (libraryOpen ? 1 : 0) }

    var body: some View {
        PaintedLibraryNavigation(gesture: gesture, targetProgress: progress,
            libraryOpen: libraryOpen, sidebarShown: sidebarShown, floating: floating,
            sidebarServerSliding: slideState.dockedSliding, sidebarSlidingOut: slideState.holdingOut,
            sidebarWidth: sidebarWidth, pageGap: pageGap, panelWidth: panelWidth, palettePresented: palettePresented,
            monitor: monitor, page: page, sidebar: sidebar, panel: panel)
    }
}

/// Animation samples request a geometry phase. One accepted phase drives the
/// card and both rails after the exact document viewport covers that phase.
private struct PaintedLibraryNavigation<Page: View, Sidebar: View, Panel: View>: View, @preconcurrency Animatable {
    @ObservedObject var gesture: LibraryGesture
    var targetProgress: CGFloat
    let libraryOpen: Bool
    let sidebarShown: Bool
    let floating: Bool
    let sidebarServerSliding: Bool
    let sidebarSlidingOut: Bool
    let sidebarWidth: CGFloat
    let pageGap: CGFloat
    let panelWidth: CGFloat
    let palettePresented: Bool
    let monitor: LibrarySwipeMonitor
    let page: Page
    let sidebar: Sidebar
    let panel: Panel
    /// The sidebar's share of the page's leading edge, interpolated by its show/hide.
    var sidebarLeading: CGFloat
    @Environment(\.displayScale) private var displayScale
    @StateObject private var paint: LibraryNavigationPaint
    private var animator: LibrarySlideAnimator { monitor.slide }
    /// The destination the last slide landed on. Differs from `targetProgress` only
    /// while `LibrarySlideAnimator` is playing a slide toward it.
    @State private var settled: CGFloat

    /// Animated toggles, and a swipe's landing, slide on the render server. Only a
    /// finger still interpolates through SwiftUI.
    private var renderServerSlide: Bool { gesture.progress == nil }

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(renderServerSlide ? 0 : targetProgress, sidebarLeading) }
        set {
            if !renderServerSlide { targetProgress = newValue.first }
            sidebarLeading = newValue.second
        }
    }

    init(gesture: LibraryGesture, targetProgress: CGFloat, libraryOpen: Bool, sidebarShown: Bool,
         floating: Bool, sidebarServerSliding: Bool, sidebarSlidingOut: Bool, sidebarWidth: CGFloat, pageGap: CGFloat, panelWidth: CGFloat, palettePresented: Bool,
         monitor: LibrarySwipeMonitor, page: Page, sidebar: Sidebar, panel: Panel) {
        self.gesture = gesture; self.targetProgress = targetProgress
        self.libraryOpen = libraryOpen; self.sidebarShown = sidebarShown; self.floating = floating
        self.sidebarServerSliding = sidebarServerSliding; self.sidebarSlidingOut = sidebarSlidingOut
        self.pageGap = pageGap
        self.sidebarWidth = sidebarWidth; self.panelWidth = panelWidth; self.palettePresented = palettePresented
        self.monitor = monitor; self.page = page; self.sidebar = sidebar; self.panel = panel
        sidebarLeading = sidebarShown ? sidebarWidth : pageGap
        _paint = StateObject(wrappedValue: LibraryNavigationPaint(progress: targetProgress))
        _settled = State(initialValue: targetProgress)
    }

    private func pageLeading(at progress: CGFloat, sidebar: CGFloat? = nil) -> CGFloat {
        let leading = (sidebar ?? (sidebarShown ? sidebarWidth : pageGap)) * (1 - progress)
            + panelWidth * progress
        return (leading * displayScale).rounded() / displayScale
    }

    /// The page's laid-out edge: exact at rest, and between the endpoints the smaller
    /// one, so the card keeps a single native width for the whole slide and moves by
    /// `offset` instead. Resizing it every frame re-laid out the window and the web
    /// view each frame (about 20 ms of main thread), dropping most of a 120 Hz slide.
    /// The width changes once, at an edge: as a slide leaves the narrow end, or as it
    /// lands there, the overhang beyond the window's trailing edge being invisible.
    private func layoutLeading(at progress: CGFloat) -> CGFloat {
        if progress <= 0 { return pageLeading(at: 0) }
        if progress >= 1 { return pageLeading(at: 1) }
        return min(pageLeading(at: 0), pageLeading(at: 1))
    }

    var body: some View {
        let serverSlide = renderServerSlide
        // On the render-server path SwiftUI holds the destination; the animator moves
        // the layers. The page keeps its widest edge until the slide lands.
        // Under a finger the page keeps that widest edge too, and everything follows the
        // finger at once: laid out at each phase, the page resized on every sample and the
        // panel waited for each repaint, so on a full profile it moved in steps while ⇧⌘L
        // stayed smooth. A close's wider paint is prepared before its first sample moves.
        let progress = min(1, max(0, targetProgress))
        // The render server is moving the layers (a toggle, a swipe's landing).
        let layerSliding = serverSlide && targetProgress != settled
        // The page on its widest edge: on the render server, or under a finger.
        let sliding = layerSliding || !serverSlide
        let leading = pageLeading(at: progress, sidebar: sidebarLeading)
        // A sidebar show/hide slides the page the same way: laid out at its widest
        // (the hidden sidebar's edge) and moved by `offset`, so SwiftUI and the window
        // lay it out once, as it lands. An opening narrows only the web view with the
        // card meanwhile (`SidebarOpeningPage`); a close's wide paint is prepared first.
        // Only with the Library fully closed: a Library phase in flight (⌘S or F6 closing
        // it with the sidebar) keeps its own layout and waits for its paint.
        // On the render server (`SidebarServerSlide`) SwiftUI lays out the destination at
        // once, keeping the page on that widest edge and cut at the card until it lands.
        let serverSidebarSliding = !sliding && progress == 0 && targetProgress == 0 && sidebarServerSliding
        let sidebarSliding = serverSidebarSliding || !sliding && progress == 0 && targetProgress == 0
            && abs(sidebarLeading - (sidebarShown ? sidebarWidth : pageGap)) > 0.01
        let laidOut = sidebarSliding ? pageGap
            : sliding ? min(pageLeading(at: 0), pageLeading(at: 1)) : layoutLeading(at: progress)
        let sidebarRest = sidebarWidth + (floating ? 2 * Look.floatingSidebarGap : 0)
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                Color.clear.frame(width: laidOut)
                // Resolve navigation geometry once per surface, rather than per leaf.
                page.environment(\.libraryNavigationPaintOwner, paint.owner)
                    .environment(\.libraryPageLeadingInset, 0)
                    .background(LayerSlideMarker { animator.register($0, as: .page) })
                    .geometryGroup()
                    // Inside the frame, so the bridge below stays on the laid-out edge.
                    .offset(x: leading - laidOut)
                    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                    .background(alignment: .topLeading) {
                        // Its native origin acknowledges which page phase AppKit
                        // installed, including split panes rounded to whole pixels.
                        // Phases that share a laid-out edge are accepted at once; only
                        // the one resize at an endpoint waits for the page's paint.
                        // Mid sidebar slide the page stays on its widest edge, so a
                        // Library phase then shares that edge and needs no paint.
                        LibraryPaintBridge(paint: paint, target: targetProgress,
                            startLeading: pageLeading(at: 0, sidebar: sidebarLeading),
                            endLeading: pageLeading(at: 1, sidebar: sidebarLeading),
                            targetLeading: laidOut,
                            currentLeading: laidOut, sidebarSliding: sidebarSliding,
                            animating: targetProgress != (gesture.progress ?? (libraryOpen ? 1 : 0)))
                            .frame(width: 0, height: 0)
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            // Offset from its laid-out edge, the card's trailing gap and corners hang past
            // the window, so the page ran to the window's edge for the whole slide. Cut it
            // where the card's trailing edge sits at rest, with the card's own corner.
            // One structure either way: a render-server slide's layers must survive the
            // update that starts it. Uncut, the plain rectangle covers the rounded one.
            .mask {
                ZStack {
                    Rectangle().padding(.trailing, pageGap > 0 && (leading - laidOut > 0.5 || serverSidebarSliding)
                                        ? pageGap + Look.pageRadius : 0)
                    RoundedRectangle(cornerRadius: Look.pageRadius)
                        .padding([.vertical, .trailing], pageGap)
                }
            }
            // The edge and offset above are already interpolated; animating them
            // again would resize the page every frame.
            .transaction(value: sidebarShown) { $0.animation = nil }
            // Not `.disabled`: flipping it re-renders every control under it, a 40 ms stall
            // as search opens and closes. `BrowserHostingView` holds keys and focus instead.
            .accessibilityHidden(palettePresented)
            // Adjacent surfaces follow the same translation, clipped at the page seam.
            // Laid out at its resting width, so its rows never reflow as it moves.
            sidebar
                .frame(width: sidebarRest, alignment: .leading)
                // Hidden, the sidebar is slid away by an offset and this keeps its frame over
                // the page's left edge, outside the sidebar's own hit testing.
                .background(LayerSlideMarker(passesClicks: { LibrarySidebarCover.hidesSidebar(in: $0) }) {
                    animator.register($0, as: .sidebar)
                })
                .geometryGroup()
                .offset(x: panelWidth * progress)
                .frame(width: sidebarRest * (1 - progress) + panelWidth * progress, alignment: .leading)
                .mask {
                    // Mid slide the sidebar's model position is already the destination and
                    // the render server moves it back; a clip here would hide it. The page
                    // and the panel, stacked above it, cover it instead. A sidebar sliding
                    // out is the same: cut here, only its trailing sliver was seen leaving.
                    Rectangle().padding(layerSliding || sidebarSlidingOut ? -10_000
                        : floating ? -2 * Look.barShadowRadius * (1 - progress) : 0)
                }
                // The floating sidebar stays over the card, as at rest; its cut shrinks it.
                .zIndex(layerSliding && !floating ? -1 : 1)
            // Keep the panel laid out offscreen. Mounting its search field and list
            // during the first directional sample otherwise stalls that frame.
            panel
                .frame(width: panelWidth)
                .overlay(alignment: .leading) {
                    LibrarySwipePosition(monitor: monitor)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
                .background(LayerSlideMarker { animator.register($0, as: .panel) })
                .geometryGroup()
                .offset(x: -panelWidth * (1 - progress))
                // A close waits for the page's paint before the card moves. Fading the
                // panel at the close itself left an empty strip beside the unmoved page.
                // On the render-server path it sits offscreen instead, ready for a slide
                // that starts before SwiftUI's update (`LibrarySlideAnimator.lead`).
                .opacity(libraryOpen || gesture.progress != nil || progress > 0 || serverSlide ? 1 : 0)
                // Disabled at the close itself, even while still visible: that is what takes
                // keyboard focus out of a Library closed by a path that cleared libraryOpen first.
                .disabled(!libraryOpen && gesture.progress == nil)
                .allowsHitTesting(libraryOpen && !palettePresented)
                .accessibilityHidden(!libraryOpen || palettePresented)
                .zIndex(1)
        }
        // The destination is laid out at once; SwiftUI must not interpolate it as well.
        .transaction(value: targetProgress) { if serverSlide { $0.animation = nil } }
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
        .background {
            LibrarySlideDriver(animator: animator, target: targetProgress, settled: settled, enabled: serverSlide,
                geometry: .init(panelWidth: panelWidth,
                                pageLeading: { pageLeading(at: $0, sidebar: sidebarLeading) },
                                floatingWidth: floating ? sidebarRest + 2 * Look.barShadowRadius : nil))
                .frame(width: 0, height: 0)
        }
        .onAppear {
            gesture.paint = paint
            animator.settle = { settled = $0 }
        }
        // No clearing on disappear: a reattached layout (a Space switch's host) can appear
        // again before its old disappearance arrives, and clearing then left every later
        // swipe without its paint, landing with a jump. The reference is weak.
    }
}

extension View {
    /// Keep the monitor on the window root: closing Library must still consume the
    /// gesture's momentum instead of handing it to the newly exposed page or sidebar.
    func librarySwipe(_ store: TabStore) -> some View {
        modifier(LibrarySwipe(store: store))
    }
}

private struct LibrarySwipe: ViewModifier {
    @ChromeObserved var store: TabStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func reconcileInput() {
        if store.profileVisible { store.librarySwipeMonitor.install(store) }
        else { store.librarySwipeMonitor.remove() }
    }

    func body(content: Content) -> some View {
        let monitor = store.librarySwipeMonitor
        content
            .onAppear { reconcileInput() }
            .onDisappear {
                if !store.profileVisible || store.window == nil || !TabStore.all.contains(where: { $0 === store }) {
                    monitor.remove()
                }
            }
            .onChange(of: store.profileVisible) { reconcileInput() }
            .onChange(of: reduceMotion) { if reduceMotion { monitor.finishForReducedMotion() } }
    }
}

/// Library sits before the first Space: the previous-Space swipe opens it from the first
/// Space's sidebar, and the next-Space swipe closes it from its panel. Right and left
/// respectively with Natural Scrolling on; the other way round with it off.
/// Decide on fingers-up and consume momentum so one gesture cannot do both.
/// Page content, vertical scrolling and other Spaces' gestures keep their recipient.
@MainActor package final class LibrarySwipeMonitor {
    /// The store's render-server slide, here so `Library.open`/`close` can lead it.
    let slide = LibrarySlideAnimator()
    private var monitor: Any?
    private weak var store: TabStore?
    private var settlement = UUID() {
        willSet {
            if settlement != newValue { store?.libraryGesture.paint?.cancel() }
        }
    }
    private var panelWidth: CGFloat = 1
    private var dragOrigin: CGFloat?
    /// An inert native marker travels with the panel. Read its presentation layer only
    /// when interrupting a landing, so a reverse swipe can take over without a jump.
    weak var presentationView: NSView?

    private var presentedProgress: CGFloat? {
        guard let view = presentationView, let layer = view.layer?.presentation(),
              let root = view.window?.contentView?.layer?.presentation() else { return nil }
        return min(1, max(0, 1 + layer.convert(.zero, to: root).x / max(1, panelWidth)))
    }
    private func panelHasArrived(at target: CGFloat) -> Bool {
        guard let presentedProgress else { return true }
        return abs(presentedProgress - target) * panelWidth <= 0.5
    }

    private var watchers: [any NSObjectProtocol] = []
    private enum Claim { case idle, undecided, mine, theirs }
    private enum Action { case close, open(UUID) }
    private var action: Action?
    private var claim = Claim.idle
    private weak var lastEvent: NSEvent?
    private var lastWasConsumed = false
    private var travel = (x: CGFloat(0), horizontal: CGFloat(0), vertical: CGFloat(0))
    /// The finger's last ~0.1 s of travel, for its speed at release.
    private var recent: [(time: TimeInterval, x: CGFloat)] = []
    /// A released close waiting on the page's paint (`settle`).
    private var heldRelease: AnyCancellable?
    /// A close swipe paints the page's wider viewport first, as ⇧⌘L does, from its first
    /// claimed sample: widened under the finger instead, the page showed its old, narrower
    /// paint for a few frames. The finger's phases wait for it, and so does a release.
    private var holdingForPaint = false
    private var afterPaint: (() -> Void)?
    /// The swipe's own paint wait, so it never cancels another close's.
    private weak var closePreparation: AnyObject?

    /// Also after the paint is in: a swipe backed out to open must not leave the page
    /// frozen at the wider width.
    private func dropClosePreparation(in store: TabStore?) {
        if let closePreparation {
            (store?.window as? VaneWindow)?.cancelLibraryClosePreparation(only: closePreparation)
        }
        closePreparation = nil
        holdingForPaint = false
        afterPaint = nil
    }
    /// Another close (⇧⌘L, Escape…) or an open can take the paint wait from under the swipe.
    private func stillHolding(in store: TabStore) -> Bool {
        let window = store.window as? VaneWindow
        if holdingForPaint, !(closePreparation.map { window?.libraryClosePending(by: $0) == true } ?? false) {
            holdingForPaint = false
            afterPaint = nil
        }
        return holdingForPaint
    }
    private var finished = false
    @MainActor private struct KeyboardOwner {
        weak var responder: NSResponder?
        weak var editorDelegate: AnyObject?
        let fieldEditor: Bool

        init(window: NSWindow?) {
            responder = window?.firstResponder
            let editor = responder as? NSTextView
            fieldEditor = editor?.isFieldEditor == true
            editorDelegate = fieldEditor ? editor?.delegate : nil
        }

        func stillOwnsKeyboard(in window: NSWindow?) -> Bool {
            guard window?.firstResponder === responder else { return false }
            // AppKit reuses one field editor across the Library and page Find.
            // Its delegate identifies the field that currently owns that editor.
            guard fieldEditor else { return true }
            return (window?.firstResponder as? NSTextView)?.delegate === editorDelegate
        }
    }
    private struct Destination {
        let open: Bool
        let space: UUID?
        let keyboard: KeyboardOwner
    }
    private var destination: Destination?

    /// Route a second gesture against the released gesture's intent while the
    /// visible layout is still landing. The browser itself changes only at rest.
    package func intendsOpen(in store: TabStore) -> Bool { destination?.open ?? store.libraryOpen }

    /// Explicit commands supersede a pending swipe, including a close issued
    /// before the opening has published its destination.
    func cancelPendingActivation(toward open: Bool? = nil) {
        guard destination != nil else { return }
        destination = nil
        guard let store else { return }
        let target: CGFloat = (open ?? store.libraryOpen) ? 1 : 0
        // A command agreeing with the released endpoint can keep the existing
        // tail and its cleanup, while retiring only the deferred activation.
        if !Motion.spaceReduced, presentationView?.window != nil,
           store.librarySwipeProgress == target { return }
        let token = UUID()
        settlement = token
        let clear = { [weak self, weak store] in
            guard let self, self.settlement == token, let store else { return }
            Motion.instant { store.librarySwipeProgress = nil }
        }
        if Motion.spaceReduced || presentationView?.window == nil || store.librarySwipeProgress == nil {
            clear()
        } else {
            // Retarget from the position actually on screen, not the old
            // animation's model endpoint. Commit that baseline before starting
            // a new curve so the opening spring cannot carry its velocity on.
            if let visible = presentedProgress {
                Motion.instant {
                    store.librarySwipeProgress = visible
                    store.window?.contentView?.layoutSubtreeIfNeeded()
                }
            }
            withAnimation(Look.librarySlide, completionCriteria: .removed) {
                store.librarySwipeProgress = target
            } completion: { [weak self, weak store] in
                guard let self, self.settlement == token else { return }
                if let paint = store?.libraryGesture.paint {
                    paint.afterPresentation(of: target, when: { [weak self] in
                        self?.panelHasArrived(at: target) ?? true
                    }, clear)
                } else { clear() }
            }
        }
    }

    private func activateDestination(in store: TabStore) {
        guard let destination else { return }
        self.destination = nil
        if destination.open {
            guard store.profileVisible, !store.libraryOpen, store.currentSpaceID == destination.space,
                  !store.creatingSpace, !store.spaceSwiping, !store.isPrivate, !store.isLittle else { return }
            store.palette = nil
            Library.open(Library.shared.section, in: store)
        } else if store.libraryOpen {
            if destination.keyboard.stillOwnsKeyboard(in: store.window) {
                Library.close(store)
            } else {
                // A newer focus request (for example page Find) owns the keyboard.
                // Retire Library without releasing that new responder.
                store.libraryOpen = false
            }
        }
    }

    func install(_ store: TabStore) {
        guard monitor == nil else { return }
        self.store = store
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self, weak store] event in
            guard let self, let store else { return event }
            return self.handle(event, in: store)
        }
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification] {
            watchers.append(NotificationCenter.default.addObserver(
                forName: name,
                object: name == NSWindow.didResignKeyNotification ? store.window : nil,
                queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reset() }
                })
        }
    }

    func remove() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        watchers.forEach(NotificationCenter.default.removeObserver)
        watchers = []
        reset()
    }

    private func reset(clearPresentation: Bool = true) {
        if clearPresentation {
            settlement = UUID()
            if let store {
                Motion.instant {
                    activateDestination(in: store)
                    slide.rest(at: store.libraryOpen ? 1 : 0)
                    store.librarySwipeProgress = nil
                }
            }
        }
        dragOrigin = nil
        claim = .idle
        action = nil
        travel = (0, 0, 0)
        recent = []
        heldRelease = nil
        dropClosePreparation(in: store)
        finished = false
        lastEvent = nil
        lastWasConsumed = false
    }

    func finishForReducedMotion() {
        settlement = UUID()
        if let store {
            Motion.instant {
                activateDestination(in: store)
                slide.rest(at: store.libraryOpen ? 1 : 0)
                store.librarySwipeProgress = nil
            }
        }
    }

    /// Finish the small navigation layout before publishing the destination to
    /// the browser. Publishing at fingers-up invalidates the controls and lists
    /// in the first animation frame, holding a quick swipe at its release point.
    private func settle(in store: TabStore, commit: Bool, waited: Bool = false) {
        heldRelease = nil
        var open = intendsOpen(in: store)
        if commit, let action {
            open = switch action { case .open: true; case .close: false }
        }
        let target: CGFloat = open ? 1 : 0
        if stillHolding(in: store) {
            if target == 0 {
                // Lands once the wider paint is in (or its deadline passes).
                afterPaint = { [weak self, weak store] in
                    guard let self, let store else { return }
                    self.settle(in: store, commit: commit, waited: true)
                }
                return
            }
        }
        if target == 1 { dropClosePreparation(in: store) }
        // A close let go before the page's wider paint, which the finger's first samples
        // asked for, has arrived: nothing has moved yet. Land once that paint is in rather
        // than restarting it, so the wait is only what WebKit still needs.
        if !waited, target == 0, store.libraryOpen, !Motion.spaceReduced,
           let paint = store.libraryGesture.paint, paint.progress == 1, paint.isPreparing {
            let resume: @MainActor @Sendable () -> Void = { [weak self, weak store] in
                guard let self, let store, self.heldRelease != nil else { return }
                self.settle(in: store, commit: commit, waited: true)
            }
            heldRelease = paint.$progress.dropFirst().first { $0 < 1 }
                .sink { _ in DispatchQueue.main.async(execute: resume) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: resume)
            return
        }
        let token = UUID()
        settlement = token
        let keyboard = !open && destination?.open == false
            ? destination!.keyboard : KeyboardOwner(window: store.window)
        let space = open && destination?.open == true ? destination?.space : store.currentSpaceID
        destination = Destination(open: open, space: space, keyboard: keyboard)
        let finish = { [weak self, weak store] in
            guard let self, self.settlement == token, let store else { return }
            self.slide.rest(at: target)
            Motion.instant {
                self.activateDestination(in: store)
                guard self.settlement == token else { return }
                store.librarySwipeProgress = nil
            }
        }
        // The render server lands it from where the finger left it, so the destination is
        // published at once, without SwiftUI interpolating the window's layout too.
        let slideHome = { [weak self, weak store] () -> Bool in
            guard let self, self.settlement == token, let store,
                  // Where the finger laid it out (`PaintedLibraryNavigation`).
                  let released = store.librarySwipeProgress ?? self.presentedProgress,
                  self.slide.lead(to: target, released: released,
                                  timing: self.landing(from: released, to: target)) else { return false }
            finish()
            return true
        }
        // After the paint wait nothing has been published under the finger: land it from
        // its release point rather than resting the slide at the end before the close.
        if waited, !Motion.spaceReduced, presentationView?.window != nil, slideHome() {
        } else if Motion.spaceReduced || presentationView?.window == nil
            || store.librarySwipeProgress == nil || store.librarySwipeProgress == target {
            finish()
        } else if slideHome() {
        } else {
            withAnimation(Look.appear, completionCriteria: .removed) {
                store.librarySwipeProgress = target
            } completion: { [weak self, weak store] in
                guard let self, self.settlement == token else { return }
                if let paint = store?.libraryGesture.paint {
                    paint.afterPresentation(of: target, when: { [weak self] in
                        self?.panelHasArrived(at: target) ?? true
                    }, finish)
                } else { finish() }
            }
        }
    }

    /// A released swipe goes the rest of the way like a Space swipe (`Look.spaceSlide`):
    /// a critically damped spring that leaves at the finger's speed and is at rest after
    /// `Look.spaceSlideDuration`. Let go short of the other end, it returns on Space's
    /// quicker cancel spring (`Look.spaceReturn`).
    private func landing(from released: CGFloat, to target: CGFloat) -> LayerSlide.Timing {
        var speed = 0.0
        if let first = recent.first, let last = recent.last, last.time - first.time > 0.008 {
            // Panel widths per second, toward the target.
            speed = Double((last.x - first.x) / CGFloat(last.time - first.time) / max(1, panelWidth)
                * (target > released ? 1 : -1))
        }
        // As a share of what is left, the unit a spring's initial velocity takes.
        let velocity = max(0, speed / Double(max(0.001, abs(target - released))))
        let returning = switch action { case .open: target == 0; case .close: target == 1; case nil: false }
        if returning { return .physical(response: 0.16, damping: 0.9, velocity: velocity, duration: nil) }
        let frequency = 2 * Double.pi / Look.spaceSlideResponse
        // Critical damping stays monotonic up to this speed: a flick cannot overshoot.
        return .physical(response: Look.spaceSlideResponse, damping: 1, velocity: min(frequency, velocity),
                         duration: Look.spaceSlideDuration)
    }

    /// Both local monitors consult this shared owner. An undecided event can pass
    /// through both, so classify and accumulate each native event exactly once.
    func handle(_ event: NSEvent, in store: TabStore) -> NSEvent? {
        guard !FirstLaunch.isPresenting else { return event }
        self.store = store
        if lastEvent === event { return lastWasConsumed ? nil : event }
        let result = process(event, in: store)
        lastEvent = event
        lastWasConsumed = result == nil
        return result
    }

    private func valid(_ action: Action, in store: TabStore) -> Bool {
        switch action {
        case .close: return intendsOpen(in: store)
        case .open(let space):
            return !intendsOpen(in: store) && !store.isPrivate && !store.isLittle
                && !store.creatingSpace && !store.spaceSwiping && store.currentSpaceID == space
        }
    }

    /// Match BrowserWindow's rail geometry, including the inset floating sidebar and
    /// Library's section-dependent width. Only inspect this at fingers-down: a gesture
    /// keeps its recipient even if the pointer moves or the panel closes beneath it.
    private func startsInNavigationArea(_ event: NSEvent, window: NSWindow, store: TabStore) -> Bool {
        let bounds = window.contentView.map { $0.convert($0.bounds, to: nil) }
            ?? NSRect(origin: .zero, size: window.frame.size)
        if intendsOpen(in: store) {
            let spaces = Library.shared.section == .spaces ? ProfileManager.shared.allSpaces.count : 0
            let width = Library.panelWidth(section: Library.shared.section, spaces: spaces,
                                          private: store.isPrivate, available: bounds.width)
            let panel = NSRect(x: bounds.minX, y: bounds.minY, width: width, height: bounds.height)
            return panel.contains(event.locationInWindow)
        }
        guard store.sidebarShown || (window as? VaneWindow)?.peekingSidebar == true else { return false }
        guard !store.spaceGesture.isOverScrollingFooter(event) else { return false }
        let inset = store.sidebarShown ? 0 : Look.floatingSidebarGap
        let sidebar = NSRect(x: bounds.minX + inset, y: bounds.minY + inset,
                             width: SidebarWidth.inWindow(store),
                             height: max(0, bounds.height - 2 * inset))
        return sidebar.contains(event.locationInWindow)
    }

    private func process(_ event: NSEvent, in store: TabStore) -> NSEvent? {
        guard let window = event.window, window === store.window,
              event.hasPreciseScrollingDeltas else { return event }
        if !event.momentumPhase.isEmpty {
            // Keep the verdict after fingers-up even though Library has now closed.
            return claim == .mine ? nil : event
        }
        guard !event.phase.isEmpty else { return event }
        if event.phase.contains(.began) {
            // A new scroll is not necessarily navigation. Let an existing landing
            // continue until this gesture actually earns ownership.
            // A released close still waiting on its paint lands first; this touch passes.
            // So does any close still waiting on its paint: a swipe would replace it.
            if heldRelease != nil || (store.window as? VaneWindow)?.libraryClosePending == true {
                claim = .theirs
                return event
            }
            reset(clearPresentation: false)
            if startsInNavigationArea(event, window: window, store: store) {
                let bounds = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
                panelWidth = Library.panelWidth(section: Library.shared.section,
                    spaces: Library.shared.section == .spaces ? ProfileManager.shared.allSpaces.count : 0,
                    private: store.isPrivate, available: bounds.width)
                if intendsOpen(in: store) { action = .close }
                else if let space = store.currentSpaceID, !store.isPrivate, !store.isLittle,
                        !store.creatingSpace, !store.spaceSwiping {
                    action = .open(space)
                }
            }
            claim = action == nil ? .theirs : .undecided
        }
        guard claim == .undecided || claim == .mine else { return event }
        if finished { return claim == .mine ? nil : event }
        guard let action else { return event }
        if claim == .undecided && !valid(action, in: store) { claim = .theirs; return event }
        if event.phase.contains(.cancelled) {
            finished = true
            if claim == .mine { settle(in: store, commit: false) }
            return claim == .mine ? nil : event
        }
        if event.phase.contains(.ended) {
            finished = true
            if claim == .mine {
                let commit: Bool
                switch action {
                case .close: commit = travel.x <= -60
                case .open(let space): commit = travel.x >= 60 && store.strip.first?.id == space
                }
                settle(in: store, commit: commit && valid(action, in: store))
            }
            return claim == .mine ? nil : event
        }
        // Read the way Space swipes are (`scrollingDeltaX`, scrolling preference and all), so
        // Library is always one step before the first Space. Reading the fingers instead put
        // "open Library" on the first Space's next-Space swipe with Natural Scrolling off.
        let dx = event.scrollingDeltaX
        travel.x += dx
        recent.append((event.timestamp, travel.x))
        recent.removeAll { event.timestamp - $0.time > 0.1 }
        travel.horizontal += abs(event.scrollingDeltaX)
        travel.vertical += abs(event.scrollingDeltaY)
        if claim == .undecided {
            // Match the sidebar's axis lock: a vertical scroll cannot later become
            // navigation as the fingers drift sideways.
            guard let sideways = Spaces.Swipe.sideways(horizontal: travel.horizontal,
                                                       vertical: travel.vertical) else { return event }
            guard sideways else { claim = .theirs; return event }
            switch action {
            case .close: claim = travel.x < 0 ? .mine : .theirs
            case .open(let space):
                // Read the strip only after a rightward horizontal gesture qualifies,
                // rather than decoding every profile's Spaces on vertical/page scrolls.
                claim = travel.x > 0 && store.strip.first?.id == space ? .mine : .theirs
            }
            if claim == .mine { NativeSidebarLiveScroll.end(in: window) }
        }
        // Battery Saver keeps the swipe, as it keeps Space swipes; only Reduce Motion drops it.
        if claim == .mine, valid(action, in: store), !Motion.spaceReduced {
            if dragOrigin == nil {
                let endpoint: CGFloat = switch action { case .close: 1; case .open: 0 }
                let sliding = slide.isSliding
                dragOrigin = store.librarySwipeProgress == nil && !sliding ? endpoint
                    : (presentedProgress ?? store.librarySwipeProgress ?? endpoint)
                settlement = UUID()
                if sliding, let dragOrigin { store.libraryGesture.paint?.takeOver(at: dragOrigin) }
                if store.libraryGesture.pageLeadingInset == nil {
                    store.libraryGesture.pageLeadingInset = store.sidebarShown || store.libraryOpen ? 0 : TabStrip.hiddenGap(store)
                }
                if case .close = action, !sliding, store.libraryOpen, store.libraryGesture.paint?.progress == 1,
                   let window = store.window as? VaneWindow {
                    closePreparation = window.prepareLibraryClose(store) { [weak self, weak store] in
                        guard let self, let store, self.holdingForPaint else { return }
                        self.holdingForPaint = false
                        if let landing = self.afterPaint {
                            self.afterPaint = nil
                            landing()
                        } else if let origin = self.dragOrigin {
                            Motion.instant {
                                store.librarySwipeProgress = min(1, max(0, origin + self.travel.x / max(1, self.panelWidth)))
                            }
                        }
                    }
                    holdingForPaint = closePreparation != nil
                }
            }
            if !stillHolding(in: store) {
                Motion.instant {
                    store.librarySwipeProgress = min(1, max(0, (dragOrigin ?? 0)
                        + travel.x / max(1, panelWidth)))
                }
            }
        }
        return claim == .mine ? nil : event
    }
}

/// No drawing or event handling: this marker lets a new gesture sample the actual
/// SwiftUI slide position without publishing model changes on every animation frame.
struct LibrarySwipePosition: NSViewRepresentable {
    let monitor: LibrarySwipeMonitor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        monitor.presentationView = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        monitor.presentationView = view
    }
}
