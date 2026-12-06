import AppKit
import QuartzCore
import SwiftUI

/// Plays an animated Library open or close on the render server.
///
/// SwiftUI lays out the destination once. The page card, the sidebar and the panel
/// are then translated back to where they were with additive Core Animation
/// translations that run down to zero, so every frame of the slide is composited
/// without the main thread: a busy or throttled app (Low Power Mode) cannot drop them.
/// Interpolating the slide through SwiftUI laid out the whole window on every frame,
/// about 13–40 ms each, which no 120 Hz display can keep up with.
///
/// Mid slide the sidebar is stacked under the page card and cut at the card's
/// leading edge by a clip that slides with it (`clipSidebar`).
///
/// Each surface carries a `LibrarySlideMarker`. The layer moved is the marker's
/// ancestor directly below the lowest layer the three surfaces share: the layer
/// SwiftUI made for that surface's geometry group. Additive animations compose with
/// whatever position SwiftUI commits, and a retarget mid-slide simply adds another.
@MainActor final class LibrarySlideAnimator {
    enum Role: CaseIterable { case page, sidebar, panel }

    /// Opt-out for A/B timing against the interpolated slide.
    static let enabled = ProcessInfo.processInfo.environment["VANE_LIBRARY_SLIDE_LEGACY"] != "1"
    private static let debug = ProcessInfo.processInfo.environment["VANE_LIBRARY_SLIDE_DEBUG"] == "1"
    private static let leads = ProcessInfo.processInfo.environment["VANE_LIBRARY_SLIDE_NO_LEAD"] != "1"
    /// Timestamped trace of the slide's main-thread work, with `VANE_LIBRARY_SLIDE_DEBUG=1`.
    static func trace(_ message: @autoclosure () -> String) {
        guard debug else { return }
        print(String(format: "LIBRARY_TRACE %.1f ", ProcessInfo.processInfo.systemUptime * 1000) + message())
    }
    private static var all: [Weak] = []
    private struct Weak { weak var animator: LibrarySlideAnimator? }

    private var markers: [Role: () -> NSView?] = [:]
    private var lastTarget: CGFloat?
    private var running = 0
    /// Called once the slide (and any retarget of it) has landed.
    var settle: ((CGFloat) -> Void)?
    private var clip: CALayer?
    private weak var clipped: CALayer?
    /// SwiftUI's own mask on the clipped layer, put back as the slide lands.
    private var displacedMask: CALayer?
    private var clipShown: CGFloat = 0
    /// What the driver last saw: whether a toggle now would slide here, and with what geometry.
    private var ready: (enabled: Bool, geometry: Geometry)?
    /// A slide started at the click, ahead of SwiftUI's layout of its destination.
    private var lead: (target: CGFloat, begin: CFTimeInterval, layers: [Role: CALayer], keys: [String])?
    private var leadZ: (layer: CALayer, z: CGFloat)?

    init() { Self.all.append(Weak(animator: self)) }

    func register(_ view: NSView, as role: Role) {
        markers[role] = { [weak view] in view }
    }

    struct Geometry {
        let panelWidth: CGFloat
        /// The page card's leading edge at a progress.
        let pageLeading: (CGFloat) -> CGFloat
        /// How much of the sidebar shows at a progress, from its own leading edge.
        func sidebarShown(_ progress: CGFloat) -> CGFloat {
            max(0, pageLeading(progress) - panelWidth * progress)
        }
    }

    /// Starts the slide toward `target` in `window` now, before the state change that
    /// asks for it is laid out. Laying out the destination takes a SwiftUI update of the
    /// whole window, 15–25 ms: the render server moves the layers as they are meanwhile,
    /// and `update` swaps in the destination's animations on the same clock.
    static func lead(in window: NSWindow?, to target: CGFloat) {
        guard leads, let window, !Motion.reduced, !BatterySaver.shared.isActive else { return }
        all.removeAll { $0.animator == nil }
        all.lazy.compactMap(\.animator)
            .first { $0.markers[.page]?()?.window === window }?.lead(to: target)
    }

    private func lead(to target: CGFloat) {
        guard lead == nil, let ready, ready.enabled, let from = lastTarget, from != target,
              let layers = movingLayers() else { return }
        let geometry = ready.geometry, begin = CACurrentMediaTime(), duration = Look.appearDuration
        var keys: [String] = []
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        func move(_ role: Role, by delta: CGFloat) {
            guard abs(delta) > 0.01 else { return }
            let key = "librarySlideLead-\(UUID())"
            layers[role]!.add(slide(from: 0, to: delta, begin: begin, duration: duration, hold: true), forKey: key)
            keys.append(key)
        }
        move(.page, by: geometry.pageLeading(target) - geometry.pageLeading(from))
        move(.sidebar, by: geometry.panelWidth * (target - from))
        move(.panel, by: geometry.panelWidth * (target - from))
        // At rest the sidebar is stacked over the page; until SwiftUI restacks it, it must
        // pass under the card.
        let sidebar = layers[.sidebar]!
        if leadZ == nil { leadZ = (sidebar, sidebar.zPosition) }
        sidebar.zPosition = -1
        clipSidebar(sidebar, content: markers[.sidebar]?()?.layer, from: geometry.sidebarShown(from),
                    to: geometry.sidebarShown(target), duration: duration, begin: begin)
        CATransaction.commit()
        CATransaction.flush()
        lead = (target, begin, layers, keys)
        // Should the state change never arrive, settle back rather than hold the layers.
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.25) { [weak self] in
            guard let self, let lead = self.lead, lead.begin == begin else { return }
            self.dropLead()
            self.restoreMask()
        }
    }

    private func dropLead() {
        guard let lead else { return }
        for layer in lead.layers.values { for key in lead.keys { layer.removeAnimation(forKey: key) } }
        self.lead = nil
    }

    private func slide(from: CGFloat, to: CGFloat, begin: CFTimeInterval, duration: TimeInterval,
                       hold: Bool = false) -> CABasicAnimation {
        let slide = CABasicAnimation(keyPath: "transform.translation.x")
        slide.fromValue = from
        slide.toValue = to
        slide.isAdditive = true
        slide.beginTime = begin
        slide.duration = duration
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        slide.fillMode = .both
        if hold { slide.isRemovedOnCompletion = false }
        return slide
    }

    func update(target: CGFloat, animated: Bool, enabled: Bool, duration: TimeInterval, geometry: Geometry) {
        ready = (enabled, geometry)
        guard let from = lastTarget else { lastTarget = target; return }
        guard target != from else { return }
        lastTarget = target
        let led = lead?.target == target ? lead?.begin : nil
        Self.trace("update target=\(target) led=\(led != nil)")
        if Self.debug { print("LIBRARY_SLIDE_LEAD target=\(target) led=\(led != nil) saved_ms=\(led.map { (CACurrentMediaTime() - $0) * 1000 } ?? 0)") }
        // In the same transaction as the destination's layout, so no frame shows both.
        dropLead()
        guard animated, duration > 0, let layers = movingLayers() else {
            DispatchQueue.main.async { [weak self] in self?.land(target) }
            return
        }
        let begin = led ?? CACurrentMediaTime()
        running += 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.running -= 1
                if self.running == 0 { self.land(self.lastTarget ?? target) }
            }
        }
        func translate(_ layer: CALayer, by delta: CGFloat) {
            guard abs(delta) > 0.01 else { return }
            layer.add(slide(from: delta, to: 0, begin: begin, duration: duration), forKey: "librarySlide-\(UUID())")
        }
        translate(layers[.page]!, by: geometry.pageLeading(from) - geometry.pageLeading(target))
        translate(layers[.sidebar]!, by: geometry.panelWidth * (from - target))
        translate(layers[.panel]!, by: geometry.panelWidth * (from - target))
        CATransaction.commit()
        // SwiftUI lays the sidebar out inside that layer during this commit, moving its
        // coordinates; place the cut once that layout is done.
        let sidebar = layers[.sidebar]!, marker = markers[.sidebar]?()?.layer
        let shown = (geometry.sidebarShown(from), geometry.sidebarShown(target))
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lastTarget == target else { return }
            self.clipSidebar(sidebar, content: marker, from: shown.0, to: shown.1,
                             duration: duration, begin: begin)
        }
    }

    /// Cut the sidebar at the page's seam, which moves at its own rate: the band above
    /// and below the page card would otherwise show it passing. A full-width clip slid
    /// left leaves `to` points showing; additive animation is honoured on translations,
    /// not on `bounds.size.width`. It stands in for SwiftUI's mask, which is open (and
    /// the sidebar stacked under the page) for the length of the slide.
    private func clipSidebar(_ layer: CALayer, content: CALayer?, from: CGFloat, to: CGFloat,
                             duration: TimeInterval, begin: CFTimeInterval) {
        var start = clipShown
        if clipped !== layer || layer.mask !== clip {
            restoreMask()
            let clip = CALayer()
            clip.backgroundColor = NSColor.black.cgColor
            clip.anchorPoint = CGPoint(x: 0, y: 0.5)
            displacedMask = layer.mask
            layer.mask = clip
            self.clip = clip
            clipped = layer
            start = from
        }
        guard let clip else { return }
        let bounds = layer.bounds
        // The marker spans the sidebar's resting frame: its leading edge is the cut's origin.
        let leading = content.map { $0.convert($0.bounds, to: layer).minX } ?? bounds.minX
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Wide enough for either end of the slide, tall enough for shadows.
        let width = max(bounds.width, 2_000)
        clip.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height + 400)
        clip.position = CGPoint(x: leading, y: bounds.midY)
        clip.setAffineTransform(CGAffineTransform(translationX: to - width, y: 0))
        CATransaction.commit()
        clipShown = to
        guard abs(start - to) > 0.01 else { return }
        clip.add(slide(from: start - to, to: 0, begin: begin, duration: duration), forKey: "librarySlide-\(UUID())")
    }

    private func restoreMask() {
        if let clipped, clipped.mask === clip { clipped.mask = displacedMask }
        clip = nil
        clipped = nil
        displacedMask = nil
        if let leadZ { leadZ.layer.zPosition = leadZ.z; self.leadZ = nil }
    }

    private func land(_ target: CGFloat) {
        guard running == 0, lastTarget == target, lead == nil else { return }
        Self.trace("land target=\(target)")
        // In one turn, so SwiftUI's clip and its landing layout commit together.
        restoreMask()
        settle?(target)
    }

    private func movingLayers() -> [Role: CALayer]? {
        var chains: [Role: [CALayer]] = [:]
        for role in Role.allCases {
            guard let view = markers[role]?(), view.window != nil, var layer = view.layer else { return nil }
            var chain = [layer]
            while let parent = layer.superlayer { chain.append(parent); layer = parent }
            chains[role] = chain
        }
        let members = chains.mapValues { Set($0.map(ObjectIdentifier.init)) }
        guard let shared = chains[.page]?.first(where: { candidate in
            members.values.allSatisfy { $0.contains(ObjectIdentifier(candidate)) }
        }) else { return nil }
        var result: [Role: CALayer] = [:]
        for (role, chain) in chains {
            guard let index = chain.firstIndex(where: { $0 === shared }), index > 0 else { return nil }
            result[role] = chain[index - 1]
        }
        if Self.debug {
            for (role, chain) in chains {
                let names = chain.prefix(while: { $0 !== shared }).map {
                    "\(type(of: $0))[\(($0.delegate as? NSView).map { String(describing: type(of: $0)) } ?? "-")] \($0.frame)"
                }
                print("LIBRARY_SLIDE_CHAIN role=\(role) moving=\(result[role].map { "\($0.frame)" } ?? "nil") chain=\(names)")
            }
        }
        return result
    }
}

/// Marks a surface for `LibrarySlideAnimator`. Its layer's ancestry finds the layer
/// SwiftUI moves for that surface.
struct LibrarySlideMarker: NSViewRepresentable {
    let animator: LibrarySlideAnimator
    let role: LibrarySlideAnimator.Role

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        animator.register(view, as: role)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

/// Hands each change of the Library's destination to the animator, with the
/// transaction that carried it: animated toggles slide, everything else lands.
struct LibrarySlideDriver: NSViewRepresentable {
    let animator: LibrarySlideAnimator
    let target: CGFloat
    let enabled: Bool
    let geometry: LibrarySlideAnimator.Geometry

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let transaction = context.transaction
        let animated = enabled && !Motion.reduced && transaction.animation != nil && !transaction.disablesAnimations
        animator.update(target: target, animated: animated, enabled: enabled,
                        duration: Look.appearDuration, geometry: geometry)
    }
}
