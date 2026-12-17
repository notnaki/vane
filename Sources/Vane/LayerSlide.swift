import AppKit
import QuartzCore
import SwiftUI

/// Moves layers SwiftUI has already drawn, on the render server.
///
/// The pattern is FLIP: commit the destination layout once, without animation, then add
/// additive translations from the old position back to zero. Every frame is then
/// composited without the main thread, so a busy or throttled app cannot drop them;
/// interpolating through SwiftUI lays out the window each frame instead.
/// Additive animations compose with whatever SwiftUI commits underneath, and a
/// retarget mid-move simply adds another.
@MainActor enum LayerSlide {
    enum Axis {
        case x, y
        var keyPath: String { self == .x ? "transform.translation.x" : "transform.translation.y" }
    }

    enum Timing {
        case easeOut(TimeInterval)
        case spring(duration: TimeInterval, bounce: CGFloat)
        /// A spring by its response and damping ratio (`Animation.spring(response:dampingFraction:)`),
        /// leaving at `velocity` (fractions of the move per second, toward its end), for
        /// `duration` or until it settles.
        case physical(response: TimeInterval, damping: Double, velocity: Double, duration: TimeInterval?)

        nonisolated static func spring(response: TimeInterval, damping: Double, velocity: Double,
                                       keyPath: String?) -> CASpringAnimation {
            let spring = CASpringAnimation(keyPath: keyPath)
            let frequency = 2 * Double.pi / response
            spring.mass = 1
            spring.stiffness = frequency * frequency
            spring.damping = 2 * damping * frequency
            spring.initialVelocity = velocity
            return spring
        }

        /// How long the move runs.
        var duration: TimeInterval {
            switch self {
            case .easeOut(let duration): duration
            case .spring(let duration, let bounce): CASpringAnimation(perceptualDuration: duration, bounce: bounce).settlingDuration
            case .physical(_, _, _, let duration?): duration
            case .physical(let response, let damping, let velocity, nil):
                Self.spring(response: response, damping: damping, velocity: velocity, keyPath: nil).settlingDuration
            }
        }
    }

    /// An additive translation from `from` to `to` points along `axis`, starting at
    /// `begin` (`CACurrentMediaTime()` clock; a past time starts it part way through).
    /// `hold` keeps it applied after it ends, until removed.
    static func animation(_ axis: Axis = .x, from: CGFloat, to: CGFloat, begin: CFTimeInterval,
                          timing: Timing, hold: Bool = false) -> CABasicAnimation {
        let animation: CABasicAnimation
        switch timing {
        case .easeOut(let duration):
            animation = CABasicAnimation(keyPath: axis.keyPath)
            animation.duration = duration
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
        case .spring(let duration, let bounce):
            let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
            spring.keyPath = axis.keyPath
            spring.duration = spring.settlingDuration
            animation = spring
        case .physical(let response, let damping, let velocity, let duration):
            let spring = Timing.spring(response: response, damping: damping, velocity: velocity, keyPath: axis.keyPath)
            spring.duration = duration ?? spring.settlingDuration
            animation = spring
        }
        animation.fromValue = from
        animation.toValue = to
        animation.isAdditive = true
        animation.beginTime = begin
        animation.fillMode = .both
        if hold { animation.isRemovedOnCompletion = false }
        animation.pinToDisplayRate(of: nil)
        return animation
    }

    /// Adds `animation` under a key of its own, so concurrent moves stack; returns the key.
    @discardableResult
    static func add(_ animation: CAAnimation, to layer: CALayer) -> String {
        let key = "layerSlide-\(UUID())"
        layer.add(animation, forKey: key)
        return key
    }

    /// For each marker view, its layer ancestor directly below the lowest layer all
    /// markers share: the layer SwiftUI made for the surface that marker sits in (a
    /// `.geometryGroup()` gives each surface one). Nil when any marker is off-window or
    /// the markers share no layer.
    static func movingLayers(for markers: [NSView]) -> [CALayer]? {
        var chains: [[CALayer]] = []
        for view in markers {
            guard view.window != nil, var layer = view.layer else { return nil }
            var chain = [layer]
            while let parent = layer.superlayer { chain.append(parent); layer = parent }
            chains.append(chain)
        }
        guard let first = chains.first else { return nil }
        let members = chains.map { Set($0.map(ObjectIdentifier.init)) }
        guard let shared = first.first(where: { candidate in
            members.allSatisfy { $0.contains(ObjectIdentifier(candidate)) }
        }) else { return nil }
        var result: [CALayer] = []
        for chain in chains {
            guard let index = chain.firstIndex(where: { $0 === shared }), index > 0 else { return nil }
            result.append(chain[index - 1])
        }
        return result
    }

    /// Cuts a moving layer at an edge that moves at its own rate, e.g. a neighbour's
    /// seam. It replaces the layer's mask for the length of the move and puts the old
    /// one back on `remove()`. Additive animation is honoured on translations and not
    /// on `bounds.size`, so the clip is a wide layer slid along instead of resized.
    // ponytail: leading-edge reveal along x only; add a y variant with a vertical user.
    @MainActor final class Reveal {
        private var clip: CALayer?
        private weak var clipped: CALayer?
        private var displaced: CALayer?
        private var shown: CGFloat = 0

        /// Shows `to` points of `layer` from `origin`'s leading edge (the layer's own
        /// when nil), animating from `from` (or from where a running reveal is).
        func reveal(_ layer: CALayer, origin: CALayer?, from: CGFloat, to: CGFloat,
                    begin: CFTimeInterval, timing: Timing) {
            var start = shown
            if clipped !== layer || layer.mask !== clip {
                remove()
                let clip = CALayer()
                clip.backgroundColor = NSColor.black.cgColor
                clip.anchorPoint = CGPoint(x: 0, y: 0.5)
                displaced = layer.mask
                layer.mask = clip
                self.clip = clip
                clipped = layer
                start = from
            }
            guard let clip else { return }
            let bounds = layer.bounds
            let leading = origin.map { $0.convert($0.bounds, to: layer).minX } ?? bounds.minX
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            // Wide enough for either end of a move, tall enough for shadows.
            let width = max(bounds.width, 2_000)
            clip.bounds = CGRect(x: 0, y: 0, width: width, height: bounds.height + 400)
            clip.position = CGPoint(x: leading, y: bounds.midY)
            clip.setAffineTransform(CGAffineTransform(translationX: to - width, y: 0))
            CATransaction.commit()
            shown = to
            guard abs(start - to) > 0.01 else { return }
            LayerSlide.add(LayerSlide.animation(from: start - to, to: 0, begin: begin, timing: timing), to: clip)
        }

        func remove() {
            if let clipped, clipped.mask === clip { clipped.mask = displaced }
            clip = nil
            clipped = nil
            displaced = nil
        }
    }
}

/// An empty layer-backed view whose layer ancestry finds the surface it sits in for
/// `LayerSlide.movingLayers`. Put it in the surface's `.background`.
///
/// The view takes the clicks on its frame. A surface that keeps that frame over the page
/// while hidden says when to let them by.
struct LayerSlideMarker: NSViewRepresentable {
    /// Asked at each click, so nothing updates as the surface hides.
    var passesClicks: @MainActor (NSWindow?) -> Bool = { _ in false }
    let register: (NSView) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = LayerSlideMarkerView()
        view.passesClicks = passesClicks
        view.wantsLayer = true
        register(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

private final class LayerSlideMarkerView: NSView {
    var passesClicks: @MainActor (NSWindow?) -> Bool = { _ in false }
    override func hitTest(_ point: NSPoint) -> NSView? {
        passesClicks(window) ? nil : super.hitTest(point)
    }
}
