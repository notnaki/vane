import AppKit
import QuartzCore
import SwiftUI

/// Plays an animated Library open or close on the render server (`LayerSlide`).
///
/// SwiftUI lays out the destination once and the page card, the sidebar and the panel
/// are translated back to where they were. Interpolating the slide through SwiftUI
/// laid out the whole window on every frame, about 13–40 ms each, which no 120 Hz
/// display can keep up with, and a throttled Mac (Low Power Mode) fell further behind.
///
/// The slide starts at the click (`lead`), before SwiftUI's update of the destination,
/// which takes 20–50 ms of main thread: the render server moves the layers as they
/// are, and `update` swaps in the destination's animations on the same clock.
///
/// Mid slide the sidebar is stacked under the page card and cut at the card's leading
/// edge by a `LayerSlide.Reveal` that slides with it.
@MainActor final class LibrarySlideAnimator {
    enum Role: CaseIterable { case page, sidebar, panel }

    struct Geometry {
        let panelWidth: CGFloat
        /// The page card's leading edge at a progress.
        let pageLeading: (CGFloat) -> CGFloat
        /// The floating sidebar's width with its shadow rim, when floating. It sits over
        /// the page and its cut shrinks with the slide rather than tracking the card's edge.
        var floatingWidth: CGFloat? = nil
        /// How much of the sidebar shows at a progress, from its own leading edge.
        func sidebarShown(_ progress: CGFloat) -> CGFloat {
            if let floatingWidth { return max(0, floatingWidth * (1 - progress)) }
            return max(0, pageLeading(progress) - panelWidth * progress)
        }
    }

    private var markers: [Role: () -> NSView?] = [:]
    private var lastTarget: CGFloat?
    private var running = 0
    /// Called once the slide (and any retarget of it) has landed.
    var settle: ((CGFloat) -> Void)?
    private let reveal = LayerSlide.Reveal()
    /// What the driver last saw: whether a toggle now would slide here, and with what geometry.
    private var ready: (enabled: Bool, geometry: Geometry)?
    /// A slide started at the click, ahead of SwiftUI's layout of its destination.
    private var lead: (target: CGFloat, begin: CFTimeInterval, timing: LayerSlide.Timing, layers: [CALayer], keys: [String])?
    /// The slides playing now, to stop should a finger take the Library over.
    private var playing: [(layer: CALayer, key: String)] = []
    /// Bumped by `stop`, whose removed slides still report completion.
    private var generation = 0
    /// A swipe's release is publishing its destination: updates still carrying the finger
    /// (a synchronous layout mid-publish) must not drop the lead that lands it.
    private var releasing = false
    /// Glides the window's traffic lights to a Library share on the slide's clock
    /// (`TrafficLightPlacementView`), so they leave with the click, not with SwiftUI's update.
    /// On the slide's own timing, so the lights land with the panel.
    var lights: ((_ library: CGFloat, _ begin: CFTimeInterval, _ timing: LayerSlide.Timing) -> Void)?

    func register(_ view: NSView, as role: Role) {
        markers[role] = { [weak view] in view }
    }

    /// The sidebar slide in flight (`slideSidebar`).
    struct SidebarSlides {
        var generation = 0
        /// Holds a sliding-out sidebar's fade at zero until it lands.
        weak var faded: CALayer?
    }
    var sidebarSlides = SidebarSlides()

    /// The sidebar's and page card's moving layers. Unlike the Library slide, a sidebar
    /// slide needs neither the panel's nor all three.
    func sidebarLayers() -> (sidebar: CALayer?, page: CALayer?)? {
        guard let layers = movingLayers() else { return nil }
        return (layers[.sidebar], layers[.page])
    }

    private func movingLayers() -> [Role: CALayer]? {
        let views = Role.allCases.compactMap { markers[$0]?() }
        guard views.count == Role.allCases.count, let layers = LayerSlide.movingLayers(for: views) else { return nil }
        return Dictionary(uniqueKeysWithValues: zip(Role.allCases, layers))
    }

    /// Starts the slide toward `target` now, before the state change that asks for it
    /// is published. True when it did: the slide no longer waits on the main thread,
    /// so work that would hold its first frame may join that update.
    /// `released` is where a finger let go (`LibrarySwipeMonitor`): the layers are laid out
    /// there, under SwiftUI's gesture geometry, and the slide lands from that point.
    func lead(to target: CGFloat, released: CGFloat? = nil, timing landing: LayerSlide.Timing? = nil) -> Bool {
        // Already leading there: a caller started it ahead of its own work.
        if lead?.target == target { return true }
        if let released, lead == nil { lastTarget = released }
        // Like Space travel, it slides in Battery Saver too: the render server moves it.
        guard !Motion.spaceReduced, !Motion.isInstant,
              lead == nil, let ready, ready.enabled || released != nil, let from = lastTarget, from != target,
              let layers = movingLayers() else { return false }
        let geometry = ready.geometry, begin = CACurrentMediaTime()
        // A swipe's landing travels the rest of the way more gently than a toggle.
        let timing = landing ?? .easeOut(Look.appearDuration), duration = timing.duration
        var moved: [CALayer] = [], keys: [String] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        func move(_ role: Role, by delta: CGFloat) {
            guard abs(delta) > 0.01, let layer = layers[role] else { return }
            let key = "librarySlideLead-\(UUID())"
            layer.add(LayerSlide.animation(from: 0, to: delta, begin: begin, timing: timing, hold: true), forKey: key)
            moved.append(layer); keys.append(key)
        }
        move(.page, by: geometry.pageLeading(target) - geometry.pageLeading(from))
        move(.sidebar, by: geometry.panelWidth * (target - from))
        move(.panel, by: geometry.panelWidth * (target - from))
        // At rest the sidebar is stacked over the page, until SwiftUI restacks it for the
        // slide: the cut keeps it off the card meanwhile. (A negative `zPosition` would
        // sink it under the window's own background too.)
        if let sidebar = layers[.sidebar] {
            reveal.reveal(sidebar, origin: markers[.sidebar]?()?.layer, from: geometry.sidebarShown(from),
                          to: geometry.sidebarShown(target), begin: begin, timing: timing)
        }
        lights?(target, begin, timing)
        CATransaction.commit()
        // A finger never lands, so the view still thinks it rests at the endpoint it left;
        // a swipe let go short of the other one leads back there. Mark it off its rest,
        // so it keeps the sliding layout until this slide lands.
        if released != nil { settle?(from); releasing = true }
        // To the render server now, ahead of the main thread's work on the state change.
        CATransaction.flush()
        lead = (target, begin, timing, moved, keys)
        // Should the state change never arrive, settle back rather than hold the layers.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.25) { [weak self] in
            guard let self, let lead = self.lead, lead.begin == begin else { return }
            self.releasing = false
            self.dropLead()
            self.restore()
            self.lights?(from, CACurrentMediaTime(), .easeOut(Look.appearDuration))
        }
        return true
    }

    /// How far a close moves the page card's leading edge left, widening the page: the
    /// width a close paints first (`VaneWindow.prepareLibraryClose`). Nil before layout.
    func closeExpansion(sidebar: CGFloat) -> CGFloat? {
        guard let ready else { return nil }
        let scale = markers[.page]?()?.window?.backingScaleFactor ?? 2
        return ready.geometry.pageLeading(1) - (sidebar * scale).rounded() / scale
    }

    /// A slide is moving the layers now: a finger taking over reads where they are.
    var isSliding: Bool { lead != nil || running > 0 }

    /// A gesture ending at `target` with no slide to play: the view rests there now, not
    /// wherever a slide the finger took over was last marked (`lead(released:)`).
    func rest(at target: CGFloat) {
        if !isSliding { settle?(target) }
    }

    private func dropLead() {
        guard let lead else { return }
        for layer in lead.layers { for key in lead.keys { layer.removeAnimation(forKey: key) } }
        self.lead = nil
    }

    /// `settled` is where the view last landed; `enabled` false hands the geometry to
    /// SwiftUI (a finger, the floating sidebar), which then needs nothing from here.
    func update(target: CGFloat, settled: CGFloat, animated: Bool, enabled: Bool, geometry: Geometry) {
        ready = (enabled, geometry)
        if !enabled, releasing { return }
        releasing = false
        let from = lastTarget
        lastTarget = target
        guard enabled else { stop(); return }
        guard let from, target != from else {
            // Back from a gesture, possibly already at its destination.
            if target != settled, running == 0, lead == nil {
                DispatchQueue.main.async { [weak self] in self?.land(target) }
            }
            return
        }
        let led = lead?.target == target ? lead?.begin : nil
        let timing = lead?.target == target ? lead?.timing ?? .easeOut(Look.appearDuration) : .easeOut(Look.appearDuration)
        let duration = timing.duration
        // In the same transaction as the destination's layout, so no frame shows both.
        dropLead()
        // A lead is the slide asked for, even when its destination is published instantly
        // (a swipe's landing, under `Motion.instant`).
        guard animated || led != nil, let layers = movingLayers() else {
            DispatchQueue.main.async { [weak self] in self?.land(target) }
            return
        }
        let begin = led ?? CACurrentMediaTime()
        let generation = generation
        running += 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == generation else { return }
                self.running -= 1
                if self.running == 0 { self.land(self.lastTarget ?? target) }
            }
        }
        func translate(_ role: Role, by delta: CGFloat) {
            guard abs(delta) > 0.01, let layer = layers[role] else { return }
            let key = LayerSlide.add(LayerSlide.animation(from: delta, to: 0, begin: begin, timing: timing), to: layer)
            playing.append((layer, key))
        }
        translate(.page, by: geometry.pageLeading(from) - geometry.pageLeading(target))
        translate(.sidebar, by: geometry.panelWidth * (from - target))
        translate(.panel, by: geometry.panelWidth * (from - target))
        CATransaction.commit()
        // A window ordered out mid slide may never report completion: land anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.5) { [weak self] in
            guard let self, self.generation == generation, self.running > 0 else { return }
            self.running = 0
            self.generation &+= 1
            self.land(self.lastTarget ?? target)
        }
        // SwiftUI lays the sidebar out inside its layer during this commit, moving its
        // coordinates (its mask's bounds origin jumps by thousands of points); place the
        // cut once that layout is done, before the commit, so no frame shows the sidebar
        // uncut over the card. Again next turn, should the layout land later.
        guard let sidebar = layers[.sidebar] else { return }
        let marker = markers[.sidebar]?()?.layer
        let shown = (geometry.sidebarShown(from), geometry.sidebarShown(target))
        let place: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.lastTarget == target else { return }
            self.reveal.reveal(sidebar, origin: marker, from: shown.0, to: shown.1, begin: begin, timing: timing)
        }
        beforeCommit = place
        installBeforeCommit()
        DispatchQueue.main.async(execute: place)
    }

    /// Runs once, after AppKit's layout of this run loop turn and before Core Animation
    /// commits it. Installed for good: an observer added during the turn's own observer
    /// callouts (where SwiftUI calls `update`) would not run until the next turn.
    private var beforeCommit: (() -> Void)?
    private var beforeCommitObserver: CFRunLoopObserver?
    private func installBeforeCommit() {
        guard beforeCommitObserver == nil else { return }
        // Core Animation commits at order 2_000_000; AppKit's display cycle runs before it.
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                          true, 1_999_999) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self, let run = self.beforeCommit else { return }
                self.beforeCommit = nil
                run()
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        beforeCommitObserver = observer
    }

    isolated deinit {
        if let beforeCommitObserver { CFRunLoopObserverInvalidate(beforeCommitObserver) }
    }

    /// A finger took over mid slide: drop what is playing, so it does not add to the
    /// positions SwiftUI now interpolates.
    private func stop() {
        releasing = false
        let led = lead != nil
        dropLead()
        guard led || !playing.isEmpty || running > 0 else { return }
        for (layer, key) in playing { layer.removeAnimation(forKey: key) }
        playing.removeAll()
        running = 0
        generation &+= 1
        restore()
    }

    private func restore() { reveal.remove() }

    private func land(_ target: CGFloat) {
        guard running == 0, lastTarget == target, lead == nil else { return }
        playing.removeAll()
        // In one turn, so SwiftUI's clip and its landing layout commit together.
        restore()
        settle?(target)
    }
}

extension LibrarySlideAnimator {
    /// Plays `slide`, whose destination SwiftUI lays out in this same transaction without
    /// animation (`SidebarServerSlide`): the sidebar's layer travels `distance` back from
    /// where it was and fades, and a docked slide moves the page card by `pageDelta`.
    /// `land` runs in the turn the last slide lands, to let go of the sliding layout.
    /// False when the surfaces are not on a window: land at once then.
    func slideSidebar(_ slide: SidebarServerSlide, distance: CGFloat, pageDelta: CGFloat,
                      land: @escaping @MainActor () -> Void) -> Bool {
        guard let layers = sidebarLayers(), let sidebar = layers.sidebar else { return false }
        let timing = slide.timing
        sidebarSlides.generation &+= 1
        let generation = sidebarSlides.generation
        // Each surface's model has already moved by this much toward the destination.
        let sign: CGFloat = slide.shown ? -1 : 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sidebarSlides.generation == generation else { return }
                self.landSidebar(land)
            }
        }
        // Begin 0: at this transaction's commit, the destination's first frame.
        LayerSlide.add(LayerSlide.animation(from: sign * distance, to: 0, begin: 0, timing: timing), to: sidebar)
        if case .docked = slide, let page = layers.page, abs(pageDelta) > 0.01 {
            LayerSlide.add(LayerSlide.animation(from: sign * pageDelta, to: 0, begin: 0, timing: timing), to: page)
            // The page's cut at the window's edge (its SwiftUI mask) is the page layer's
            // mask, so it rode the slide: an opening cut the page `pageDelta` short of the
            // window's edge, baring the ground there until it landed. Held still on screen,
            // the page slides under it and `SidebarOpeningPage` fills it to that edge.
            if slide.shown, let mask = page.mask {
                LayerSlide.add(LayerSlide.animation(from: -sign * pageDelta, to: 0, begin: 0, timing: timing), to: mask)
            }
        }
        // SwiftUI fades the sidebar with its slide; a hidden one is held drawn while it leaves.
        let fadeKey = "sidebarSlideFade"
        let fading = sidebar.animation(forKey: fadeKey) != nil
        let fade: CABasicAnimation
        if case .spring(let duration, let bounce) = timing {
            let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
            spring.duration = spring.settlingDuration
            fade = spring
        } else {
            fade = CABasicAnimation()
            fade.duration = timing.duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        }
        fade.keyPath = "opacity"
        fade.fromValue = fading ? sidebar.presentation()?.opacity ?? 0 : (slide.shown ? 0 : 1)
        fade.toValue = slide.shown ? 1 : 0
        fade.fillMode = .both
        fade.isRemovedOnCompletion = slide.shown
        fade.pinToDisplayRate(of: nil)
        sidebar.add(fade, forKey: fadeKey)
        sidebarSlides.faded = slide.shown ? nil : sidebar
        CATransaction.commit()
        // A window ordered out mid slide may never report completion: land anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + timing.duration + 0.5) { [weak self] in
            guard let self, self.sidebarSlides.generation == generation else { return }
            self.landSidebar(land)
        }
        return true
    }

    private func landSidebar(_ land: @MainActor () -> Void) {
        sidebarSlides.generation &+= 1
        // With SwiftUI's own hide, in this turn's commit.
        sidebarSlides.faded?.removeAnimation(forKey: "sidebarSlideFade")
        sidebarSlides.faded = nil
        land()
    }
}

/// Hands each change of the Library's destination to the animator, with the
/// transaction that carried it: animated toggles slide, everything else lands.
struct LibrarySlideDriver: NSViewRepresentable {
    let animator: LibrarySlideAnimator
    let target: CGFloat
    let settled: CGFloat
    let enabled: Bool
    let geometry: LibrarySlideAnimator.Geometry

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let transaction = context.transaction
        let animated = enabled && !Motion.spaceReduced && transaction.animation != nil && !transaction.disablesAnimations
        animator.update(target: target, settled: settled, animated: animated, enabled: enabled, geometry: geometry)
    }
}
